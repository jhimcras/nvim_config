local M = {}

function M.setup()
    require('calendric').setup {
        border_fade = 0.5,
        round_corners = true,
        week_start = 0,
    }
end

return M
