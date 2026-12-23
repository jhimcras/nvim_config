local M = {}

local ut = require('nvim_config.util.map')

local byte = string.byte
local quote, escape = byte('"'), byte('\\')
local object_open, object_close = byte('{'), byte('}')
local array_open, array_close = byte('['), byte(']')
local space, tab, carriage_return = byte(' '), byte('\t'), byte('\r')
local colon, comma, newline = byte(':'), byte(','), byte('\n')
local minus, zero, nine = byte('-'), byte('0'), byte('9')
local upper_a, upper_z = byte('A'), byte('Z')
local lower_a, lower_z = byte('a'), byte('z')

-- Return the first byte at or after pos that is not whitespace. Like the other
-- per-byte loops here it stays JIT-compiled; pattern matching per token does not.
local function next_token(text, pos)
    local token = byte(text, pos)
    while token == space or (token and token >= tab and token <= carriage_return) do
        pos = pos + 1
        token = byte(text, pos)
    end
    return token
end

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
            if keys and next_token(text, pos + 1) == colon then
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

-- jq replaces invalid UTF-8 bytes with U+FFFD, so reject them up front. The
-- byte loop is JIT-compiled; pattern matching over a large buffer is not.
local function valid_utf8(text)
    local pos = 1
    while pos <= #text do
        local lead = byte(text, pos)
        if lead >= 0x80 then
            if lead < 0xC2 or lead > 0xF4 then return false end
            -- Narrower second byte: no overlong, surrogate or out-of-range sequence.
            local low = lead == 0xE0 and 0xA0 or lead == 0xF0 and 0x90 or 0x80
            local high = lead == 0xED and 0x9F or lead == 0xF4 and 0x8F or 0xBF
            for _ = 1, lead < 0xE0 and 1 or lead < 0xF0 and 2 or 3 do
                pos = pos + 1
                local c = byte(text, pos)
                if not c or c < low or c > high then return false end
                low, high = 0x80, 0xBF
            end
        end
        pos = pos + 1
    end
    return true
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

local function is_digit(token)
    return token and token >= zero and token <= nine
end

-- Return the first number literal outside strings at or after pos and the
-- position after it, so jq output can be checked against the input (jq clamps
-- exponents beyond double range).
local function next_number(text, pos)
    while pos <= #text do
        local token = byte(text, pos)
        if token == quote then
            pos = pos + 1
            while pos <= #text and byte(text, pos) ~= quote do
                if byte(text, pos) == escape then pos = pos + 1 end
                pos = pos + 1
            end
        elseif is_digit(token) or (token == minus and is_digit(byte(text, pos + 1))) then
            -- Plain integers ending at a comma or newline need no pattern match.
            local last = pos
            while is_digit(byte(text, last + 1)) do last = last + 1 end
            local following = byte(text, last + 1)
            if following == comma or following == newline then return text:sub(pos, last), last + 1 end
            local literal = text:match('^%-?%d+%.?%d*[eE]?[+-]?%d*', pos)
            return literal, pos + #literal
        end
        pos = pos + 1
    end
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

-- Return the first input number literal with a leading zero or a bare decimal
-- point (jq drops both) or whose value jq did not reproduce, and the reason.
local function changed_number(input, output)
    local literal, pos = next_number(input, 1)
    local after, after_pos = next_number(output, 1)
    while literal do
        -- jq prints neither form, so an identical literal has none.
        if literal ~= after then
            if literal:find('^%-?0%d') then return literal, 'has a leading zero' end
            if literal:find('%.%D') or literal:find('%.$') then
                return literal, 'has no digits after the decimal point'
            end
            if not after or number_value(literal) ~= number_value(after) then
                return literal, 'cannot be preserved by jq'
            end
        end
        literal, pos = next_number(input, pos)
        after, after_pos = next_number(output, after_pos or #output + 1)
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

local function split_lines(text)
    local lines = {}
    local first = 1
    local last = text:find('\n', first, true)
    while last do
        lines[#lines + 1] = text:sub(first, last - 1)
        first = last + 1
        last = text:find('\n', first, true)
    end
    if first <= #text then lines[#lines + 1] = text:sub(first) end
    return lines
end

local function run_jq(args, line1, line2)
    local lines = vim.api.nvim_buf_get_lines(0, line1 - 1, line2, false)
    local input = table.concat(lines, '\n')
    if input:find('\0', 1, true) then
        vim.notify('NUL byte in JSON: buffer left unchanged', vim.log.levels.WARN)
        return
    end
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
    -- system() plus split_lines() is faster than systemlist() on large output.
    local output = vim.fn.system(args, input)
    if vim.v.shell_error ~= 0 then
        vim.notify((output:gsub('\n$', '')), vim.log.levels.ERROR)
        return
    end
    local out = split_lines(output)
    -- jq succeeds without output when the input is only whitespace.
    if #out == 0 then
        vim.notify('No JSON value: buffer left unchanged', vim.log.levels.WARN)
        return
    end
    -- A json buffer holds one document; jsonl and untyped buffers may hold many.
    if vim.bo.filetype == 'json' and multiple_values(out) then
        vim.notify('Extra top-level JSON value: buffer left unchanged', vim.log.levels.WARN)
        return
    end
    local changed, reason = changed_number(input, output)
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
