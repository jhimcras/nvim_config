local M = {}

local ut = require('nvim_config.util.map')

local byte = string.byte
local quote, escape = byte('"'), byte('\\')
local object_open, object_close = byte('{'), byte('}')
local array_open, array_close = byte('['), byte(']')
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

local function run_jq(args, line1, line2)
    local lines = vim.api.nvim_buf_get_lines(0, line1 - 1, line2, false)
    local input = table.concat(lines, '\n')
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
