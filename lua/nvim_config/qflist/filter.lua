local M = {}
local api = vim.api
local tag = require('nvim_config.qflist.tag')
local filter_chains = {}  -- list id -> chain (window ids change on lclose/lopen)

-- Id of the list shown in winid: the quickfix list for the quickfix window,
-- else the window's location list.
local function list_id(winid)
    if winid == 0 then winid = vim.api.nvim_get_current_win() end
    local info = vim.fn.getwininfo(winid)[1]
    if info and info.quickfix == 1 and info.loclist == 0 then
        return vim.fn.getqflist({ id = 0 }).id
    end
    return vim.fn.getloclist(winid, { id = 0 }).id
end

local function record_filter(id, term, bang)
    local label = bang and ('!' .. term) or term
    filter_chains[id] = filter_chains[id] or {}
    table.insert(filter_chains[id], label)
    vim.cmd 'redrawstatus!'
end

function M.get_filter_chain(loclist_winid)
    return filter_chains[list_id(loclist_winid)]
end

function M.set_filter_chain(loclist_winid, chain)
    filter_chains[list_id(loclist_winid)] = chain
    tag.update_loclist_sl(loclist_winid)
    vim.cmd 'redrawstatus!'
end

function M.clear_filter_chain(winid)
    filter_chains[list_id(winid)] = nil
end

function M.setup()
    local last_keep  -- the keep indices of the latest filter_list call

    -- hits: 0-based indices of items whose text matches; bufs: each item's
    -- bufnr (empty when no buffer name matches); named: bufnrs whose name
    -- matches. Returns the 0-based indices of the items to keep, in order.
    M._keep_indices = function(n, hits, bufs, named, bang)
        local hit = {}
        for _, i in ipairs(hits) do hit[i] = true end
        local by_name = {}
        for _, b in ipairs(named) do by_name[b] = true end
        local keep = {}
        for i = 0, n - 1 do
            local matches = hit[i] or (bufs[i + 1] ~= nil and by_name[bufs[i + 1]]) or false
            if matches ~= bang then keep[#keep + 1] = i end
        end
        last_keep = keep
        return keep
    end

    -- { idx = n } for the kept item that takes over from the current entry
    -- (1-based `idx` in the original list): itself, else the next kept item,
    -- else the last one. Empty when nothing is kept.
    M._kept_idx = function(idx)
        for line, i in ipairs(last_keep) do
            if i >= idx - 1 then return { idx = line } end
        end
        return #last_keep > 0 and { idx = #last_keep } or vim.empty_dict()
    end

    -- 0-based indices of the texts matching the Vim regex `pat`. A Vimscript
    -- match() loop costs ~6us per hit; vim.regex does the scan in Lua.
    M._hits = function(texts, pat)
        local re = vim.regex(pat)
        local hits = {}
        for i, text in ipairs(texts) do
            if re:match_str(text) then hits[#hits + 1] = i - 1 end
        end
        return hits
    end

    -- Items stay in Vim's native list: converting 100k quickfix dicts to Lua
    -- and back costs far more than the filtering. match() over the list of
    -- texts compiles the pattern once, and buffer names are matched once per
    -- buffer instead of once per item.
    -- `set` is a set*list() call up to its action; `what` is a dict expression
    -- merged into its dict, evaluated before the call replaces the list.
    -- Returns the 0-based indices of the kept items in the original list.
    local function filter_list(get, set, pat, bang, what)
        local p = vim.fn.string(pat)
        last_keep = nil
        vim.api.nvim_exec2(table.concat({
            'let s:flt_items = ' .. get,
            "let s:flt_texts = map(copy(s:flt_items), 'v:val.text')",
            "let s:flt_hits = luaeval('require\"nvim_config.qflist.filter\"._hits(_A[1], _A[2])', [s:flt_texts, " .. p .. '])',
            -- Candidate buffers: every existing one plus 0 (bufname(0) is the
            -- alternate buffer, as before). A pattern that matches an empty
            -- name also matches items whose buffer no longer exists, so then
            -- take the candidates from the items themselves.
            'let s:flt_named = match("", ' .. p .. ") >= 0 ? uniq(sort(map(copy(s:flt_items), 'v:val.bufnr'), 'n')) : [0] + map(getbufinfo(), 'v:val.bufnr')",
            "call filter(s:flt_named, 'match(bufname(v:val), " .. p:gsub("'", "''") .. ") >= 0')",
            "let s:flt_bufs = empty(s:flt_named) ? [] : map(copy(s:flt_items), 'v:val.bufnr')",
            "let s:flt_keep = luaeval('require\"nvim_config.qflist.filter\"._keep_indices(_A[1], _A[2], _A[3], _A[4], _A[5])', [len(s:flt_items), s:flt_hits, s:flt_bufs, s:flt_named, " .. (bang and 'v:true' or 'v:false') .. '])',
            -- List indexing walks the linked list, so index through 256-item chunks.
            "let s:flt_chunks = map(range(0, len(s:flt_items) - 1, 256), 's:flt_items[v:val : v:val + 255]')",
            'call ' .. set .. "extend({'items': map(s:flt_keep, 's:flt_chunks[v:val / 256][v:val % 256]')}, " .. what .. '))',
            'unlet s:flt_items s:flt_texts s:flt_hits s:flt_named s:flt_bufs s:flt_keep s:flt_chunks',
        }, '\n'), {})
        local keep = last_keep
        last_keep = nil
        return keep
    end

    -- Replacing the items resets the current entry to 1, so in_place sets it too.
    local function kept_idx(get_idx)
        return "luaeval('require\"nvim_config.qflist.filter\"._kept_idx(_A)', " .. get_idx .. '.idx)'
    end

    local function strip_pat(raw) return raw:gsub('^/', ''):gsub('/$', '') end

    -- Like M.cfilter, for the current window's location list.
    function M.lfilter(term, bang, in_place)
        local keep
        local winid = vim.api.nvim_get_current_win()
        -- Items belong to the file window (filewinid).
        local info = vim.fn.getloclist(winid, { filewinid = 0 })
        local owner = (info.filewinid and info.filewinid ~= 0) and info.filewinid or winid
        local get = 'getloclist(' .. owner .. ')'
        if in_place then
            keep = filter_list(get, 'setloclist(' .. owner .. ", [], 'r', ", term, bang,
                kept_idx('getloclist(' .. owner .. ", {'idx': 0})"))
        else
            local chain = filter_chains[list_id(winid)]
            keep = filter_list(get, 'setloclist(' .. owner .. ", [], ' ', ", term, bang,
                "{'title': getloclist(" .. owner .. ", {'title': 0}).title}")
            filter_chains[list_id(winid)] = chain and vim.deepcopy(chain) or nil
        end
        record_filter(list_id(winid), term, bang)
        return keep
    end

    local function handle_lfilter(opts)
        M.lfilter(strip_pat(opts.args), opts.bang)
    end

    -- As the built-in cfilter, :Cfilter pushes the result as a new list so
    -- :colder returns to the unfiltered one; it keeps the title and carries
    -- the filter chain over. in_place replaces the current list instead.
    -- Returns the 0-based indices of the kept items in the original list.
    function M.cfilter(term, bang, in_place)
        local chain = filter_chains[vim.fn.getqflist({ id = 0 }).id]
        local keep
        if in_place then
            keep = filter_list('getqflist()', "setqflist([], 'r', ", term, bang, kept_idx("getqflist({'idx': 0})"))
        else
            keep = filter_list('getqflist()', "setqflist([], ' ', ", term, bang, "{'title': getqflist({'title': 0}).title}")
            filter_chains[vim.fn.getqflist({ id = 0 }).id] = chain and vim.deepcopy(chain) or nil
        end
        record_filter(vim.fn.getqflist({ id = 0 }).id, term, bang)
        return keep
    end

    local function handle_cfilter(opts)
        M.cfilter(strip_pat(opts.args), opts.bang)
    end

    api.nvim_create_user_command('Lfilter', handle_lfilter, { nargs = '+', bang = true, force = true })
    api.nvim_create_user_command('Cfilter', handle_cfilter, { nargs = '+', bang = true, force = true })

end

return M
