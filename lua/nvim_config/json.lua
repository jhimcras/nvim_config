local M = {}

local ut = require('nvim_config.util.map')

local byte = string.byte
local quote, escape = byte('"'), byte('\\')
local object_open, object_close = byte('{'), byte('}')
local array_open, array_close = byte('['), byte(']')
local space = byte(' ')
local upper_a, upper_z = byte('A'), byte('Z')
local lower_a, lower_z = byte('a'), byte('z')

-- Find the first duplicate object key and non-standard number before jq can
-- drop or coerce them. Leave syntax errors to jq.
local function check_json(text)
    local stack = {}
    local pos = 1
    local bad
    while pos <= #text do
        local token = byte(text, pos)
        if token == quote then
            local first = pos
            local escaped = false
            pos = pos + 1
            while pos <= #text and byte(text, pos) ~= quote do
                if byte(text, pos) == escape then
                    escaped = true
                    pos = pos + 1
                end
                pos = pos + 1
            end
            if pos > #text then break end
            local keys = stack[#stack]
            if keys and text:find('^%s*:', pos + 1) then
                local key = text:sub(first + 1, pos - 1)
                if escaped then
                    local ok, decoded = pcall(vim.json.decode, text:sub(first, pos))
                    if ok then key = decoded end
                end
                if keys[key] then return key end
                keys[key] = true
            end
        elseif token == object_open then
            stack[#stack + 1] = {}
        elseif token == array_open then
            stack[#stack + 1] = false
        elseif token == object_close or token == array_close then
            stack[#stack] = nil
        elseif (token >= upper_a and token <= upper_z) or (token >= lower_a and token <= lower_z) then
            local word = text:match('^%a+', pos)
            if not bad and (word == 'NaN' or word == 'Infinity') then bad = word end
            pos = pos + #word - 1
        end
        pos = pos + 1
    end
    return nil, bad
end

-- jq replaces invalid UTF-8 bytes with U+FFFD, so reject them up front.
-- Each valid multibyte sequence becomes one ASCII byte; any byte >= 0x80 left
-- over is invalid (stray, overlong, surrogate or out-of-range sequence).
local utf8_sequences = {
    '[\194-\223][\128-\191]',
    '\224[\160-\191][\128-\191]', '[\225-\236\238\239][\128-\191][\128-\191]',
    '\237[\128-\159][\128-\191]',
    '\240[\144-\191][\128-\191][\128-\191]', '[\241-\243][\128-\191][\128-\191][\128-\191]',
    '\244[\128-\143][\128-\191][\128-\191]',
}

local function valid_utf8(text)
    for _, sequence in ipairs(utf8_sequences) do
        text = text:gsub(sequence, '.')
    end
    return not text:find('[\128-\255]')
end

-- jq replaces an unpaired \uD800-\uDFFF escape with U+FFFD; return the first one.
local function lone_surrogate(text)
    local pos = 1
    local in_string, high = false, nil
    while pos <= #text do
        local c = byte(text, pos)
        if not in_string then
            in_string = c == quote
            pos = pos + 1
        elseif c == escape then
            local unit = text:match('^u(%x%x%x%x)', pos + 1)
            local code = unit and tonumber(unit, 16) or 0
            if code >= 0xDC00 and code <= 0xDFFF then
                if not high then return '\\u' .. unit end
                high = nil
            else
                if high then return high end
                if code >= 0xD800 and code <= 0xDBFF then high = '\\u' .. unit end
            end
            pos = pos + (unit and 6 or 2)
        else
            if high then return high end
            in_string = c ~= quote
            pos = pos + 1
        end
    end
    return high
end

-- Collect number literals outside strings, in document order, so jq output can
-- be checked against the input (jq clamps exponents beyond double range).
local function numbers(text)
    local list = {}
    local pos = 1
    while pos <= #text do
        local token = byte(text, pos)
        if token == quote then
            pos = pos + 1
            while pos <= #text and byte(text, pos) ~= quote do
                if byte(text, pos) == escape then pos = pos + 1 end
                pos = pos + 1
            end
            pos = pos + 1
        else
            local literal = text:match('^%-?%d+%.?%d*[eE]?[+-]?%d*', pos)
            if literal then
                list[#list + 1] = literal
                pos = pos + #literal
            else
                pos = pos + 1
            end
        end
    end
    return list
end

-- Exact decimal value as "sign digits e exponent", independent of notation.
local function number_value(literal)
    local sign, int, frac, exp = literal:match('^(%-?)(%d+)%.?(%d*)[eE]?([+-]?%d*)$')
    if not sign then return literal end
    local digits = (int .. frac):gsub('^0+', '')
    if digits == '' then return '0' end
    local trailing = #digits:match('0*$')
    digits = digits:sub(1, #digits - trailing)
    local exponent = (tonumber(exp) or 0) - #frac + trailing
    return sign .. digits .. 'e' .. string.format('%.0f', exponent)
end

-- Return the first input number literal with a leading zero (jq drops it) or
-- whose value jq did not reproduce, and the reason.
local function changed_number(input, output)
    local before, after = numbers(input), numbers(output)
    for i, literal in ipairs(before) do
        if literal:find('^%-?0%d') then return literal, 'has a leading zero' end
        if not after[i] or number_value(literal) ~= number_value(after[i]) then
            return literal, 'cannot be preserved by jq'
        end
    end
end

-- jq formats every value of a stream. In its output only a new top-level value
-- starts a line with something other than indentation or a closing bracket.
local function multiple_values(out)
    for i = 2, #out do
        local first = byte(out[i])
        if first ~= space and first ~= object_close and first ~= array_close then return true end
    end
    return false
end

local function run_jq(args, line1, line2)
    local lines = vim.api.nvim_buf_get_lines(0, line1 - 1, line2, false)
    local input = table.concat(lines, '\n')
    if not valid_utf8(input) then
        vim.notify('Invalid UTF-8 in JSON: buffer left unchanged', vim.log.levels.WARN)
        return
    end
    local surrogate = lone_surrogate(input)
    if surrogate then
        vim.notify('Unpaired surrogate ' .. surrogate .. ' in JSON: buffer left unchanged', vim.log.levels.WARN)
        return
    end
    local dup, bad = check_json(input)
    if dup then
        vim.notify('Duplicate JSON key "' .. dup .. '": buffer left unchanged', vim.log.levels.WARN)
        return
    end
    if bad then
        vim.notify('Invalid JSON value ' .. bad .. ': buffer left unchanged', vim.log.levels.WARN)
        return
    end
    local out = vim.fn.systemlist(args, input)
    if vim.v.shell_error ~= 0 then
        vim.notify(table.concat(out, '\n'), vim.log.levels.ERROR)
        return
    end
    -- A json buffer holds one document; jsonl and untyped buffers may hold many.
    if vim.bo.filetype == 'json' and multiple_values(out) then
        vim.notify('Extra top-level JSON value: buffer left unchanged', vim.log.levels.WARN)
        return
    end
    local changed, reason = changed_number(input, table.concat(out, '\n'))
    if changed then
        vim.notify('JSON number ' .. changed .. ' ' .. reason .. ': buffer left unchanged', vim.log.levels.WARN)
        return
    end
    vim.api.nvim_buf_set_lines(0, line1 - 1, line2, false, out)
end

function M.pretty(line1, line2)
    run_jq({ 'jq', '.' }, line1, line2)
end

function M.oneline(line1, line2)
    run_jq({ 'jq', '-c', '.' }, line1, line2)
end

function M.setup()
    if vim.fn.executable('jq') ~= 1 then return end

    local api = vim.api
    api.nvim_create_autocmd('FileType', { pattern = 'json', callback = function()
        ut.nnoremap('<leader>jp', '<cmd>JsonPretty<cr>', { 'buffer' })
        ut.nnoremap('<leader>jo', '<cmd>JsonOneline<cr>', { 'buffer' })
        ut.xnoremap('<leader>jp', ':JsonPretty<cr>', { 'buffer' })
        ut.xnoremap('<leader>jo', ':JsonOneline<cr>', { 'buffer' })
    end })
end

return M
