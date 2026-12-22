-- Decoration namespaces per window. Extmarks are buffer-wide, but what a row looks
-- like depends on the window (width, cursor row), so a buffer shown in several
-- windows gets one set of namespaces for each, scoped to it.
local M = {}

local bases = {
    wrap = 'markdown_visual_wrap',
    deco = 'rendermark_deco',
    html = 'rendermark_html',
}
local views = {} -- win -> { win, buf, scoped, wrap, deco, html }
local owned = {} -- ns id -> true

local function namespaces(suffix)
    local ids = {}
    for kind, name in pairs(bases) do
        ids[kind] = vim.api.nvim_create_namespace(name .. suffix)
        owned[ids[kind]] = true
    end
    return ids
end
local shared = namespaces('')

-- The window's namespaces; `changed` when it switched between shared and scoped.
function M.get(win)
    local buf = vim.api.nvim_win_get_buf(win)
    local scoped = #vim.fn.win_findbuf(buf) > 1
    local view = views[win]
    if view and view.buf == buf and view.scoped == scoped then return view, false end
    if view then M.clear(view) end
    local ids = shared
    if scoped then
        ids = namespaces('_win_' .. win)
        for kind in pairs(bases) do vim.api.nvim__ns_set(ids[kind], { wins = { win } }) end
    end
    view = { win = win, buf = buf, scoped = scoped, wrap = ids.wrap, deco = ids.deco, html = ids.html }
    views[win] = view
    return view, true
end

function M.clear(view)
    if not vim.api.nvim_buf_is_valid(view.buf) then return end
    vim.api.nvim_buf_clear_namespace(view.buf, view.wrap, 0, -1)
    vim.api.nvim_buf_clear_namespace(view.buf, view.deco, 0, -1)
    require('nvim_config.rendermark.html').clear_view(view.buf, view.html)
end

function M.drop(win)
    if views[win] then M.clear(views[win]) end
    views[win] = nil
end

function M.owned(ns_id)
    return owned[ns_id] or false
end

-- Marks of `ns_id` are drawn in this window.
function M.visible(view, ns_id)
    return not owned[ns_id] or ns_id == view.wrap or ns_id == view.deco or ns_id == view.html
        or ns_id == shared.html
end

return M
