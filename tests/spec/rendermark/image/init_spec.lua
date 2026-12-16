-- rendermark.image: image size parsing/cache, cursor render gate, layout helpers.

local image = require('nvim_config.rendermark.image')
local image_backend = require('nvim_config.rendermark.image.backend')
local util = require('nvim_config.util')
local H = require('tests.spec.rendermark.image.helpers')

describe('neopp image provider compatibility', function()
  local old_img, old_ui_img, old_state

  before_each(function()
    old_img, old_ui_img = package.loaded['neopp.img'], vim.ui.img
    old_state = rawget(_G, '__rendermark_image_backend')
    package.loaded['neopp.img'] = nil
    rawset(_G, '__rendermark_image_backend', nil)
  end)

  after_each(function()
    package.loaded['neopp.img'], vim.ui.img = old_img, old_ui_img
    rawset(_G, '__rendermark_image_backend', old_state)
  end)

  it('detects the legacy provider after attach and prefers the dedicated module', function()
    local backend = image_backend.new({})
    vim.ui.img = { set = function() end }
    assert.is_false(backend.img_available())

    local legacy = { __neopp = true, set = function() end }
    vim.ui.img = legacy
    assert.is_true(backend.img_available())
    assert.equals(legacy, backend.provider())

    local current = { set = function() end }
    package.loaded['neopp.img'] = current
    assert.equals(current, backend.provider())
  end)
end)

-- Reload the module for fresh module-local state.
local function fresh_image()
  package.loaded['nvim_config.rendermark.image'] = nil
  return require('nvim_config.rendermark.image')
end

local function bytes(arr)
  return string.char(unpack(arr))
end

-- 100x50 fixtures, header-only (parse reads just the leading bytes).
local PNG = bytes({
  137, 80, 78, 71, 13, 10, 26, 10,  -- signature
  0, 0, 0, 13,                      -- IHDR length
  73, 72, 68, 82,                   -- "IHDR"
  0, 0, 0, 100,                     -- width  = 100
  0, 0, 0, 50,                      -- height = 50
})

local JPEG = bytes({
  255, 216,        -- SOI
  255, 192,        -- SOF0 marker
  0, 11,           -- segment length
  8,               -- precision
  0, 50,           -- height = 50
  0, 100,          -- width  = 100
  1, 34, 0, 0, 0,  -- component data / pad
})

local WEBP = bytes({
  82, 73, 70, 70,  -- "RIFF"
  0, 0, 0, 0,      -- file size
  87, 69, 66, 80,  -- "WEBP"
  86, 80, 56, 88,  -- "VP8X"
  0, 0, 0, 0,      -- chunk size
  0,               -- flags
  0, 0, 0,         -- reserved
  99, 0, 0,        -- width  - 1 (u24le) = 99  -> 100
  49, 0, 0,        -- height - 1 (u24le) = 49  -> 50
})

local function tmpfile(data)
  local p = vim.fn.tempname()
  local f = assert(io.open(p, 'wb'))
  f:write(data)
  f:close()
  return p
end

describe('parse_image_size', function()
  it('decodes a PNG header', function()
    assert.same({ width = 100, height = 50, format = 'png' }, image.parse_image_size(PNG))
  end)

  it('decodes a JPEG SOF0 header', function()
    assert.same({ width = 100, height = 50, format = 'jpeg' }, image.parse_image_size(JPEG))
  end)

  it('decodes a WEBP VP8X header', function()
    assert.same({ width = 100, height = 50, format = 'webp' }, image.parse_image_size(WEBP))
  end)

  it('returns nil for garbage / truncated / non-string input', function()
    assert.is_nil(image.parse_image_size('not an image at all'))
    assert.is_nil(image.parse_image_size(''))
    assert.is_nil(image.parse_image_size(nil))
    assert.is_nil(image.parse_image_size('\137PNG\r\n\026\n'))  -- signature only, < 24 bytes
  end)
end)

describe('read_image_size cache', function()
  it('reads dimensions from a real file', function()
    local img = fresh_image()
    assert.same({ width = 100, height = 50, format = 'png' }, img.read_image_size(tmpfile(PNG)))
  end)

  it('serves a second read from cache without reopening the file', function()
    local img = fresh_image()
    local path = tmpfile(PNG)
    assert.same({ width = 100, height = 50, format = 'png' }, img.read_image_size(path))

    local orig = io.open
    local opens = 0
    io.open = function(...) opens = opens + 1; return orig(...) end
    local second = img.read_image_size(path)
    io.open = orig

    assert.same({ width = 100, height = 50, format = 'png' }, second)
    assert.equals(0, opens)
  end)

  it('invalidates when the file changes', function()
    local img = fresh_image()
    local path = tmpfile(PNG)
    assert.same({ width = 100, height = 50, format = 'png' }, img.read_image_size(path))

    -- Overwrite with a different image (different size + format).
    local f = assert(io.open(path, 'wb')); f:write(JPEG); f:close()
    assert.same({ width = 100, height = 50, format = 'jpeg' }, img.read_image_size(path))
  end)

  it('returns nil for a missing file', function()
    local img = fresh_image()
    assert.is_nil(img.read_image_size(vim.fn.tempname() .. '_does_not_exist.png'))
  end)
end)

describe('cursor_block_id', function()
  local blocks = { { start_row = 2, end_row = 5 }, { start_row = 10, end_row = 12 } }

  it('returns the block identity when the cursor is inside (boundaries inclusive)', function()
    assert.equals('2:5', image.cursor_block_id(2, blocks))
    assert.equals('2:5', image.cursor_block_id(3, blocks))
    assert.equals('2:5', image.cursor_block_id(5, blocks))
    assert.equals('10:12', image.cursor_block_id(11, blocks))
  end)

  it('returns empty when the cursor is outside every block', function()
    assert.equals('', image.cursor_block_id(0, blocks))
    assert.equals('', image.cursor_block_id(7, blocks))
    assert.equals('', image.cursor_block_id(20, blocks))
  end)

  it('handles an empty or nil block list', function()
    assert.equals('', image.cursor_block_id(3, {}))
    assert.equals('', image.cursor_block_id(3, nil))
  end)
end)

describe('cursor_active_block_sig', function()
  before_each(function() image.set_diagram_source(H.fence_source()) end)
  after_each(function() image.clear_diagram_source() end)

  it('reflects whether the cursor sits inside a diagram block', function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      'intro',        -- row 0
      '```plantuml',  -- row 1  (fence open)
      '@startuml',     -- row 2
      'a -> b',        -- row 3
      '@enduml',       -- row 4
      '```',           -- row 5  (fence close)
      'outro',        -- row 6
    })
    vim.bo[buf].filetype = 'markdown'
    vim.api.nvim_win_set_buf(0, buf)

    vim.api.nvim_win_set_cursor(0, { 4, 0 })  -- 1-based line 4 = row 3, inside block [1,5]
    assert.is_truthy(image.cursor_active_block_sig():find('=1:5', 1, true))

    vim.api.nvim_win_set_cursor(0, { 1, 0 })  -- row 0, outside
    assert.equals('', image.cursor_active_block_sig())

    vim.api.nvim_win_set_buf(0, vim.api.nvim_create_buf(false, true))
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)

  it('is empty for a non-markdown buffer', function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '```plantuml', '@startuml', '@enduml', '```' })
    vim.bo[buf].filetype = 'lua'
    vim.api.nvim_win_set_buf(0, buf)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    assert.equals('', image.cursor_active_block_sig())
    vim.api.nvim_win_set_buf(0, vim.api.nvim_create_buf(false, true))
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)

  it('is empty while focus is in another buffer even if a markdown window cursor is in a diagram block', function()
    local original_win = vim.api.nvim_get_current_win()
    local markdown_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(markdown_buf, 0, -1, false, {
      'intro',
      '```plantuml',
      '@startuml',
      'a -> b',
      '@enduml',
      '```',
      'outro',
    })
    vim.bo[markdown_buf].filetype = 'markdown'
    vim.api.nvim_win_set_buf(original_win, markdown_buf)
    vim.api.nvim_win_set_cursor(original_win, { 4, 0 })

    local other_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[other_buf].filetype = 'TelescopePrompt'
    vim.cmd('botright split')
    local other_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(other_win, other_buf)

    assert.equals('', image.cursor_active_block_sig())

    vim.api.nvim_set_current_win(original_win)
    assert.is_truthy(image.cursor_active_block_sig():find('=1:5', 1, true))

    pcall(vim.api.nvim_win_close, other_win, true)
    vim.api.nvim_win_set_buf(original_win, vim.api.nvim_create_buf(false, true))
    pcall(vim.api.nvim_buf_delete, markdown_buf, { force = true })
    pcall(vim.api.nvim_buf_delete, other_buf, { force = true })
  end)
end)

describe('handle_cursor_moved gate', function()
  it('renders only when the active-block signature changes', function()
    local img = fresh_image()
    local sends = 0
    img.send_images = function() sends = sends + 1 end
    local sig = ''
    img.cursor_active_block_sig = function() return sig end

    sig = '';          img.handle_cursor_moved()  -- nil -> '' : first observation, render
    assert.equals(1, sends)
    sig = '';          img.handle_cursor_moved()  -- '' -> '' : no change, skip
    assert.equals(1, sends)
    sig = 'w1=2:5';    img.handle_cursor_moved()  -- enter a block
    assert.equals(2, sends)
    sig = 'w1=2:5';    img.handle_cursor_moved()  -- move within the same block, skip
    assert.equals(2, sends)
    sig = 'w1=10:12';  img.handle_cursor_moved()  -- move into a different block
    assert.equals(3, sends)
    sig = '';          img.handle_cursor_moved()  -- leave the block
    assert.equals(4, sends)
  end)

  it('also renders when the stub image-row signature changes', function()
    local img = fresh_image()
    local sends = 0
    img.send_images = function() sends = sends + 1 end
    img.cursor_active_block_sig = function() return '' end
    local stub = ''
    img.stub_cursor_sig = function() return stub end

    stub = '';      img.handle_cursor_moved()  -- first observation, render
    assert.equals(1, sends)
    stub = 'w1=4';  img.handle_cursor_moved()  -- cursor enters an image row
    assert.equals(2, sends)
    stub = 'w1=4';  img.handle_cursor_moved()  -- still on the row, skip
    assert.equals(2, sends)
    stub = '';      img.handle_cursor_moved()  -- leaves the image row
    assert.equals(3, sends)
  end)
end)

describe('build_stub_box_rows', function()
  local function row_text(chunks)
    local s = {}
    for _, c in ipairs(chunks or {}) do s[#s + 1] = c[1] end
    return table.concat(s)
  end

  it('draws a single box across virt_h rows, anchored at column 0', function()
    local rows = image.build_stub_box_rows(
      { { name = 'a.png', w_px = 100, h_px = 50, start_cell = 0 } }, 3, 10)
    assert.is_truthy(rows[0]); assert.is_truthy(rows[1]); assert.is_truthy(rows[2])
    assert.is_nil(rows[3])
    local top = row_text(rows[0])
    assert.equals('+', top:sub(1, 1))
    assert.equals('+', top:sub(-1))
    assert.equals(10, #top)  -- box_w = round(100/10) = 10 cells
    local mid = row_text(rows[1])
    assert.equals('|', mid:sub(1, 1))
    assert.equals('|', mid:sub(-1))
  end)

  it('lays multiple images side-by-side, normalized so the leftmost is at col 0', function()
    local rows = image.build_stub_box_rows({
      { name = 'a.png', w_px = 100, h_px = 50, start_cell = 0 },   -- cols 0..9
      { name = 'b.png', w_px = 100, h_px = 50, start_cell = 15 },  -- cols 15..24
    }, 3, 10)
    local top = row_text(rows[0])
    assert.equals(25, #top)
    assert.equals('+', top:sub(1, 1))     -- first box opens
    assert.equals('+', top:sub(10, 10))   -- first box closes
    assert.equals(' ', top:sub(11, 11))   -- gap between boxes
    assert.equals('+', top:sub(16, 16))   -- second box opens (col 15, 1-based 16)
    assert.equals('+', top:sub(25, 25))   -- second box closes
  end)

  it('keeps the right stub in place when the middle error text is long', function()
    for _, height in ipairs({ 1, 3 }) do
      local boxes = {
        { name = 'red', w_px = 120, h_px = 50, start_cell = 0 },
        { name = 'bad', w_px = 120, h_px = 50, start_cell = 14 },
        { name = 'green', w_px = 120, h_px = 50, start_cell = 28 },
      }
      local before = image.build_stub_box_rows(boxes, height, 10)
      boxes[2].error_text = '[neopp: image display failed: 아주긴파일이름.png]'
      local failed = image.build_stub_box_rows(boxes, height, 10)
      for row = 0, height - 1 do
        local function suffix(chunks)
          local text = row_text(chunks)
          for n = 0, vim.fn.strchars(text) do
            if vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, n)) == 28 then
              return vim.fn.strcharpart(text, n)
            end
          end
        end
        assert.equals(suffix(before[row]), suffix(failed[row]))
        assert.equals(vim.fn.strdisplaywidth(row_text(before[row])),
          vim.fn.strdisplaywidth(row_text(failed[row])))
      end
      boxes[2].error_text = nil
      assert.same(before, image.build_stub_box_rows(boxes, height, 10))
    end
  end)

  it('bumps overlapping boxes right so they never collide', function()
    local rows = image.build_stub_box_rows({
      { name = 'a.png', w_px = 100, h_px = 50, start_cell = 0 },  -- cols 0..9
      { name = 'b.png', w_px = 100, h_px = 50, start_cell = 3 },  -- bumped to col 10
    }, 3, 10)
    assert.equals(20, #row_text(rows[0]))  -- two adjacent 10-wide boxes
  end)

  it('renders a single-line label when virt_h <= 1', function()
    local rows = image.build_stub_box_rows(
      { { name = 'a.png', w_px = 100, h_px = 50, start_cell = 0 } }, 1, 10)
    assert.is_truthy(rows[0])
    assert.is_nil(rows[1])
  end)

  it('returns no rows for an empty box list', function()
    assert.same({}, image.build_stub_box_rows({}, 3, 10))
  end)

  it('keeps the leftmost box at its start_cell so leading prose can push it right', function()
    local rows = image.build_stub_box_rows(
      { { name = 'a.png', w_px = 100, h_px = 50, start_cell = 4 } }, 1, 10)
    local top = row_text(rows[0])
    assert.equals('    ', top:sub(1, 4))  -- 4-cell leading offset preserved
    assert.equals('[', top:sub(5, 5))     -- single-line label begins after the offset
  end)
end)

describe('build_image_text_rows', function()
  local function row_text(chunks)
    local s = {}
    for _, c in ipairs(chunks or {}) do s[#s + 1] = c[1] end
    return table.concat(s)
  end

  it('bottom-aligns a short segment on the last visual row', function()
    local rows = image.build_image_text_rows(
      { { text = 'hi', start_cell = 0, width_cells = 10 } }, 3, {})
    assert.is_nil(rows[0])
    assert.is_nil(rows[1])
    assert.equals('hi', row_text(rows[2]))
  end)

  it('positions the segment at its start_cell', function()
    local rows = image.build_image_text_rows(
      { { text = 'hi', start_cell = 4, width_cells = 10 } }, 1, {})
    assert.equals('    hi', row_text(rows[0]))
  end)

  it('wraps within the slot width, stacking bottom-aligned', function()
    local rows = image.build_image_text_rows(
      { { text = 'aa bb cc', start_cell = 0, width_cells = 3 } }, 3, {})
    assert.equals('aa', row_text(rows[0]))
    assert.equals('bb', row_text(rows[1]))
    assert.equals('cc', row_text(rows[2]))
  end)

  it('clips from the top when the wrapped text is taller than the band', function()
    local rows = image.build_image_text_rows(
      { { text = 'aa bb cc', start_cell = 0, width_cells = 3 } }, 2, {})
    assert.equals('bb', row_text(rows[0]))  -- 'aa' (top) dropped
    assert.equals('cc', row_text(rows[1]))
  end)

  it('merges multiple segments onto the same visual row by column', function()
    local rows = image.build_image_text_rows({
      { text = 'lead', start_cell = 0, width_cells = 10 },
      { text = 'end', start_cell = 20, width_cells = 10 },
    }, 1, {})
    assert.equals('lead' .. string.rep(' ', 16) .. 'end', row_text(rows[0]))
  end)

  it('returns no rows for an empty segment list', function()
    assert.same({}, image.build_image_text_rows({}, 3, {}))
  end)
end)

describe('layout_image_line fit', function()
  local cell_w, cell_h = 10, 18
  local function layout(images, opts)
    opts = opts or {}
    opts.cell_w = cell_w; opts.cell_h = cell_h; opts.gap_px = cell_w
    opts.max_ratio = 1.0; opts.max_rows = 30
    opts.clip_x_px = 0; opts.clip_y_px = 0
    opts.clip_width_px = opts.text_right_px; opts.clip_height_px = 1000
    return image.layout_image_line(images, opts)
  end
  local function right_edge(layouts)
    local last = layouts[#layouts]
    return last.dest_x_px + last.display_width_px
  end
  local two = {
    { source_width = 600, source_height = 400, byte_col = 0,  byte_end_col = 10, col = 0,  anchor_x_px = 0 },
    { source_width = 600, source_height = 400, byte_col = 40, byte_end_col = 50, col = 40, anchor_x_px = 400 },
  }

  it('keeps the band within text_right_px when wide gaps are reserved', function()
    -- Used to overflow (1150px in 1000px) when only images were shrunk.
    local layouts = layout(two, { text_left_px = 0, text_right_px = 1000,
      row_start_x_override = 300, gaps_px = { 310 } })
    assert.is_true(right_edge(layouts) <= 1000)
  end)

  it('shrinks gaps too when images alone cannot fit a narrow window', function()
    local layouts = layout(two, { text_left_px = 0, text_right_px = 400,
      row_start_x_override = 300, gaps_px = { 310 } })
    assert.is_true(right_edge(layouts) <= 400)
  end)

  it('does not alter a single image with no reserved gaps', function()
    local layouts = layout({ two[1] }, { text_left_px = 0, text_right_px = 1000 })
    assert.is_true(right_edge(layouts) <= 1000)
    assert.equals(600, layouts[1].display_width_px)  -- source width, unshrunk
  end)

  it('fits two images packed with the default gap (no text layout)', function()
    local layouts = layout(two, { text_left_px = 0, text_right_px = 1000 })
    assert.is_true(right_edge(layouts) <= 1000)
  end)

  it('reserves a trailing slot so prose after the last image keeps room', function()
    -- Without trailing_px the trailing text slot collapsed to < 1 cell.
    local layouts = layout(two, { text_left_px = 0, text_right_px = 1000,
      row_start_x_override = 0, gaps_px = { 260 }, trailing_px = 70 })
    local last = layouts[#layouts]
    local last_right_cell = last.grid_col + math.ceil(last.display_width_px / cell_w)
    local text_right_cell = math.floor(1000 / cell_w)
    assert.is_true(text_right_cell - last_right_cell >= 6)  -- room for ~6-cell trailing
  end)
end)

describe('compute_preview_placement', function()
  it('places a diagram preview when the fence start is scrolled above the viewport', function()
    local img = fresh_image()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      'intro',
      'more intro',
      'still intro',
      '```plantuml',
      '@startuml',
      'class Test1',
      'class Base',
      'class Test2',
      'Base <-- Test1',
      '@enduml',
      '```',
    })

    local old_block_height = img.diagram_block_span
    img.set_diagram_source(H.fence_source())
    local old_screenpos = img.safe_screenpos
    local old_columns = vim.o.columns
    local old_lines = vim.o.lines
    local old_cmdheight = vim.o.cmdheight

    img.diagram_block_span = function() return 8 end
    img.safe_screenpos = function(_, lnum, col)
      if lnum < 7 then
        return { row = 0, col = 0, curscol = 0, endcol = 0 }
      end
      return { row = lnum - 5, col = 7 + col - 1, curscol = 7 + col - 1, endcol = 7 + col - 1 }
    end
    vim.o.columns = 81
    vim.o.lines = 40
    vim.o.cmdheight = 1

    local place = img.compute_preview_placement({
      buf = buf,
      win = 1007,
      w = { wincol = 1, textoff = 6 },
      start_row = 3,
    }, {
      source_width = 181,
      source_height = 169,
    }, 10, 18)

    img.diagram_block_span = old_block_height
    img.safe_screenpos = old_screenpos
    vim.o.columns = old_columns
    vim.o.lines = old_lines
    vim.o.cmdheight = old_cmdheight
    pcall(vim.api.nvim_buf_delete, buf, { force = true })

    assert.is_truthy(place)
    assert.equals(19, place.width)
    assert.equals(10, place.height)
    assert.equals(6, place.row)
    assert.equals(6, place.col)
    local visible_block_top = 1
    local visible_block_bottom = 5
    assert.is_false(place.row <= visible_block_bottom and visible_block_top < place.row + place.height)
  end)

  it('does not place a diagram preview over another visible diagram block', function()
    local img = fresh_image()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      '# test',
      '',
      '## plantuml',
      '```plantuml',
      '@startuml',
      'class Test1',
      'class Base',
      'class Test2',
      'Base <-- Test1',
      '@enduml',
      '```',
      '',
      '```plantuml',
      '@startuml',
      'class What',
      '@enduml',
      '```',
    })

    local old_block_height = img.diagram_block_span
    img.set_diagram_source(H.fence_source())
    local old_screenpos = img.safe_screenpos
    local old_columns = vim.o.columns
    local old_lines = vim.o.lines
    local old_cmdheight = vim.o.cmdheight

    img.diagram_block_span = function(_, start_row)
      return start_row == 12 and 5 or 8
    end
    img.safe_screenpos = function(_, lnum, col)
      local rows = {
        [5] = 2, [6] = 3, [7] = 4, [8] = 5, [9] = 6, [10] = 7, [11] = 8,
        [13] = 10, [14] = 11, [15] = 12, [16] = 13, [17] = 14,
      }
      local row = rows[lnum]
      if not row then
        return { row = 0, col = 0, curscol = 0, endcol = 0 }
      end
      return { row = row, col = 7 + col - 1, curscol = 7 + col - 1, endcol = 7 + col - 1 }
    end
    vim.o.columns = 80
    vim.o.lines = 24
    vim.o.cmdheight = 1

    local place = img.compute_preview_placement({
      buf = buf,
      win = 1000,
      w = { wincol = 1, textoff = 6 },
      start_row = 12,
    }, {
      source_width = 86,
      source_height = 68,
    }, 10, 18)

    img.diagram_block_span = old_block_height
    img.safe_screenpos = old_screenpos
    vim.o.columns = old_columns
    vim.o.lines = old_lines
    vim.o.cmdheight = old_cmdheight
    pcall(vim.api.nvim_buf_delete, buf, { force = true })

    assert.is_truthy(place)
    assert.equals(9, place.width)
    assert.equals(4, place.height)
    assert.equals(14, place.row)
    assert.equals(6, place.col)
  end)

  it('uses the right-side preview when top and bottom are blocked but the code rectangle is clear', function()
    local img = fresh_image()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      '# test',
      '',
      '## plantuml',
      '```plantuml',
      '@startuml',
      'class Test1',
      'class Base',
      'class Test2',
      'Base <-- Test1',
      '@enduml',
      '```',
      '',
      '```plantuml',
      '@startuml',
      'class What',
      '@enduml',
      '```',
    })

    local old_block_height = img.diagram_block_span
    img.set_diagram_source(H.fence_source())
    local old_screenpos = img.safe_screenpos
    local old_columns = vim.o.columns
    local old_lines = vim.o.lines
    local old_cmdheight = vim.o.cmdheight

    img.diagram_block_span = function(_, start_row)
      return start_row == 3 and 8 or 5
    end
    img.safe_screenpos = function(_, lnum, col)
      local rows = {
        [4] = 2, [5] = 3, [6] = 4, [7] = 5, [8] = 6, [9] = 7, [10] = 8, [11] = 9,
        [13] = 9, [14] = 10, [15] = 11, [16] = 12, [17] = 13,
      }
      local row = rows[lnum]
      if not row then
        return { row = 0, col = 0, curscol = 0, endcol = 0 }
      end
      return { row = row, col = 7 + col - 1, curscol = 7 + col - 1, endcol = 7 + col - 1 }
    end
    vim.o.columns = 81
    vim.o.lines = 40
    vim.o.cmdheight = 1

    local place = img.compute_preview_placement({
      buf = buf,
      win = 1000,
      w = { wincol = 1, textoff = 6 },
      start_row = 3,
    }, {
      source_width = 181,
      source_height = 169,
    }, 10, 18)

    img.diagram_block_span = old_block_height
    img.safe_screenpos = old_screenpos
    vim.o.columns = old_columns
    vim.o.lines = old_lines
    vim.o.cmdheight = old_cmdheight
    pcall(vim.api.nvim_buf_delete, buf, { force = true })

    assert.is_truthy(place)
    assert.equals(19, place.width)
    assert.equals(10, place.height)
    assert.equals(1, place.row)
    assert.equals(21, place.col)
  end)

  it('shrinks a preview too big for every side into the largest free side', function()
    local img = fresh_image()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      'intro',
      'more intro',
      'still intro',
      '```plantuml',
      '@startuml',
      'class Test1',
      'class Base',
      'class Test2',
      'Base <-- Test1',
      '@enduml',
      '```',
    })

    local old_block_height = img.diagram_block_span
    img.set_diagram_source(H.fence_source())
    local old_screenpos = img.safe_screenpos
    local old_columns = vim.o.columns
    local old_lines = vim.o.lines
    local old_cmdheight = vim.o.cmdheight

    -- Block on screen rows 5..12 (0-based), columns 6..20; 23 usable rows.
    img.diagram_block_span = function() return 8 end
    img.safe_screenpos = function(_, lnum, col)
      return { row = lnum + 2, col = 7 + col - 1, curscol = 7 + col - 1, endcol = 7 + col - 1 }
    end
    vim.o.columns = 80
    vim.o.lines = 24
    vim.o.cmdheight = 1

    local ps = { buf = buf, win = 1000, w = { wincol = 1, textoff = 6 }, start_row = 3 }
    -- Editor-fit 80x12 cells: taller than the space above (5) and below (10),
    -- wider than the space left (6) and right (59) of the block.
    local place = img.compute_preview_placement(ps, { source_width = 4000, source_height = 1000 }, 10, 18)
    -- Fits whole below the block: the priority placement is unchanged.
    local small = img.compute_preview_placement(ps, { source_width = 400, source_height = 100 }, 10, 18)

    img.diagram_block_span = old_block_height
    img.safe_screenpos = old_screenpos
    vim.o.columns = old_columns
    vim.o.lines = old_lines
    vim.o.cmdheight = old_cmdheight
    pcall(vim.api.nvim_buf_delete, buf, { force = true })

    -- Below (80x10 cells) beats above (80x5), right (59x23) and left (6x23).
    assert.is_truthy(place)
    assert.same({ row = 13, col = 6, width = 72, height = 10, disp_w = 720, disp_h = 180 }, place)
    assert.is_false(place.row <= 12 and 5 < place.row + place.height)

    assert.same({ row = 13, col = 6, width = 40, height = 6, disp_w = 400, disp_h = 100 }, small)
  end)
end)

describe('image backend', function()
  it('uses the source block, not the carrier buffer or temp path, for preview ids', function()
    local img = fresh_image()
    local id1 = img.preview_image_id({ buf = 6, start_row = 12 }, { disp_w = 86, disp_h = 68 })
    local id2 = img.preview_image_id({ buf = 6, start_row = 12 }, { disp_w = 86, disp_h = 68 })
    local id3 = img.preview_image_id({ buf = 6, start_row = 3 }, { disp_w = 86, disp_h = 68 })

    assert.equals(id1, id2)
    assert.equals('preview:6:12:86x68', id1)
    assert.are_not.equals(id1, id3)
  end)

  it('can still compute the old carrier-buffer preview id for cleanup', function()
    local img = fresh_image()
    local id = img.preview_legacy_image_id(14, '/tmp/source.png', { disp_w = 181, disp_h = 169 })

    assert.matches('^preview:14:%x%x%x%x%x%x%x%x:181x169$', id)
  end)

  it('keeps live ids across backend instances so reloads can delete stale images', function()
    local old_img = package.loaded['neopp.img']
    local old_store = rawget(_G, '__rendermark_image_backend')
    rawset(_G, '__rendermark_image_backend', nil)

    local calls = {}
    package.loaded['neopp.img'] = {
      set = function(id) calls[#calls + 1] = 'set:' .. id end,
      del = function(id) calls[#calls + 1] = 'del:' .. id end,
    }

    local first = image_backend.new({})
    first.apply_payload({ { id = 'old', path = '/tmp/old.png' } })
    local second = image_backend.new({})
    second.apply_payload({})

    package.loaded['neopp.img'] = old_img
    rawset(_G, '__rendermark_image_backend', old_store)

    assert.same({ 'set:old', 'del:old' }, calls)
  end)

  it('delete_image removes an id from the live set immediately', function()
    local old_img = package.loaded['neopp.img']
    local old_store = rawget(_G, '__rendermark_image_backend')
    rawset(_G, '__rendermark_image_backend', nil)

    local calls = {}
    package.loaded['neopp.img'] = {
      set = function(id) calls[#calls + 1] = 'set:' .. id end,
      del = function(id) calls[#calls + 1] = 'del:' .. id end,
    }

    local b = image_backend.new({})
    b.apply_payload({ { id = 'preview:old', path = '/tmp/old.png' } })
    b.delete_image('preview:old')
    b.apply_payload({})

    package.loaded['neopp.img'] = old_img
    rawset(_G, '__rendermark_image_backend', old_store)

    assert.same({ 'set:preview:old', 'del:preview:old' }, calls)
  end)
end)

describe('util.debounce', function()
  it('coalesces rapid calls into a single trailing invocation', function()
    local count = 0
    local d = util.debounce(function() count = count + 1 end, 20)
    d(); d(); d()
    assert.equals(0, count)  -- nothing has fired synchronously
    vim.wait(200, function() return count > 0 end)
    assert.equals(1, count)
  end)

  it('fires again for a call made after the interval elapses', function()
    local count = 0
    local d = util.debounce(function() count = count + 1 end, 20)
    d()
    vim.wait(200, function() return count >= 1 end)
    assert.equals(1, count)
    d()
    vim.wait(200, function() return count >= 2 end)
    assert.equals(2, count)
  end)

  it('invokes with the most recent call arguments', function()
    local got
    local d = util.debounce(function(x) got = x end, 20)
    d('a'); d('b')
    vim.wait(200, function() return got ~= nil end)
    assert.equals('b', got)
  end)
end)

describe('resolve_image_path', function()
  local buf

  before_each(function() buf = vim.api.nvim_create_buf(false, true) end)
  after_each(function() pcall(vim.api.nvim_buf_delete, buf, { force = true }) end)

  it('returns nil for protocol URLs and empty input', function()
    assert.is_nil(image.resolve_image_path(buf, 'http://example.com/y.png'))
    assert.is_nil(image.resolve_image_path(buf, 'https://example.com/y.png'))
    assert.is_nil(image.resolve_image_path(buf, ''))
  end)

  it('resolves a relative path to an absolute path', function()
    local p = image.resolve_image_path(buf, 'foo.png')
    assert.is_truthy(p)
    assert.is_true(require('nvim_config.rendermark.image.scan').is_absolute_path(p, vim.fn.has('win32') == 1))
    assert.is_truthy(p:find('foo.png', 1, true))
  end)

  -- Windows regression: mixed-slash absolute paths were treated as relative.
  it('classifies Windows absolute paths as absolute', function()
    local scan = require('nvim_config.rendermark.image.scan')
    assert.is_true(scan.is_absolute_path('C:\\Users\\me/work_data/1787.jpg', true))
    assert.is_true(scan.is_absolute_path('C:/work_data/1787.jpg', true))
    assert.is_true(scan.is_absolute_path('\\\\server\\share\\a.jpg', true))
    assert.is_true(scan.is_absolute_path('\\work_data\\a.jpg', true))
    assert.is_false(scan.is_absolute_path('work_data/a.jpg', true))
    assert.is_false(scan.is_absolute_path('./a.jpg', true))
  end)

  it('classifies POSIX paths as absolute only when rooted', function()
    local scan = require('nvim_config.rendermark.image.scan')
    assert.is_true(scan.is_absolute_path('/home/me/a.jpg', false))
    assert.is_false(scan.is_absolute_path('C:\\Users\\me\\a.jpg', false))
    assert.is_false(scan.is_absolute_path('a.jpg', false))
  end)
end)

describe('scan_markdown_image_text', function()
  it('extracts an image link with byte offsets', function()
    local buf = vim.api.nvim_create_buf(false, true)
    local result = {}
    image.scan_markdown_image_text(buf, 0, 'see ![alt](missing.png) end', result, {})
    assert.equals(1, #result)
    assert.equals('missing.png', result[1].raw_path)
    assert.equals('not_found', result[1].error)  -- file does not exist
    assert.equals(4, result[1].byte_col)          -- '!' is the 5th byte -> s-1 = 4
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)

  it('ignores a line with no image link', function()
    local buf = vim.api.nvim_create_buf(false, true)
    local result = {}
    image.scan_markdown_image_text(buf, 0, 'just plain text', result, {})
    assert.equals(0, #result)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)

  it('treats image links inside inline code as literal text', function()
    local buf = vim.api.nvim_create_buf(false, true)
    local result = {}
    image.scan_markdown_image_text(buf, 0, 'see `![a](x.png)` and ``a ![b](y.png)`` then ![c](z.png)', result, {})
    vim.api.nvim_buf_delete(buf, { force = true })
    assert.equals(1, #result)
    assert.equals('z.png', result[1].raw_path)
    assert.is_false(image.line_has_image_link('see `![a](x.png)` here'))
    assert.is_true(image.line_has_image_link('see `code` ![a](x.png)'))
  end)
end)

-- ---------------------------------------------------------------------------
-- Diagram preview configuration (mode/auto/split) + pure geometry helpers.
-- ---------------------------------------------------------------------------

describe('preview_config (setup normalization)', function()
  local function cfg(opts)
    local img = fresh_image()
    img.setup({ diagram = { preview = opts } })
    return img.preview_config()
  end

  it('defaults to float/auto with a right vertical cursor split', function()
    local c = cfg(nil)
    assert.equals('float', c.mode)
    assert.equals(true, c.auto)
    assert.equals('right', c.split.position)
    assert.equals('vertical', c.split.direction)
    assert.equals(0.5, c.split.size)
    assert.equals('cursor', c.split.lifecycle)
  end)

  it('falls back to float for an unknown mode', function()
    assert.equals('float', cfg({ mode = 'bogus' }).mode)
    assert.equals('split', cfg({ mode = 'split' }).mode)
  end)

  it("resolves size = 'half' to 0.5", function()
    assert.equals(0.5, cfg({ split = { size = 'half' } }).split.size)
  end)

  it("keeps size = 'fit'", function()
    assert.equals('fit', cfg({ split = { size = 'fit' } }).split.size)
  end)

  it('falls back to right for an invalid position', function()
    assert.equals('right', cfg({ split = { position = 'sideways' } }).split.position)
  end)

  it('infers direction from position', function()
    assert.equals('vertical', cfg({ split = { position = 'left' } }).split.direction)
    assert.equals('vertical', cfg({ split = { position = 'right' } }).split.direction)
    assert.equals('horizontal', cfg({ split = { position = 'top' } }).split.direction)
    assert.equals('horizontal', cfg({ split = { position = 'bottom' } }).split.direction)
  end)

  it('respects auto = false and an explicit persistent lifecycle', function()
    local c = cfg({ auto = false, split = { lifecycle = 'persistent' } })
    assert.equals(false, c.auto)
    assert.equals('persistent', c.split.lifecycle)
  end)

  it('falls back to cursor for an invalid lifecycle', function()
    assert.equals('cursor', cfg({ split = { lifecycle = 'wat' } }).split.lifecycle)
  end)
end)

describe('resolve_split_size', function()
  it('treats a fraction < 1 as a ratio of the host extent', function()
    assert.equals(60, image.resolve_split_size(0.5, 120))
    assert.equals(30, image.resolve_split_size(0.3, 100))
  end)

  it('treats a value >= 1 as an absolute cell count', function()
    assert.equals(80, image.resolve_split_size(80, 120))
  end)

  it('clamps to [1, total]', function()
    assert.equals(120, image.resolve_split_size(200, 120))
    assert.equals(1, image.resolve_split_size(0.001, 120))
  end)

  it('defaults to half on a non-positive / non-number size', function()
    assert.equals(60, image.resolve_split_size(0, 120))
    assert.equals(60, image.resolve_split_size(-1, 120))
    assert.equals(60, image.resolve_split_size('nope', 120))
  end)
end)

describe('fit_split_size', function()
  local wide = { source_width = 600, source_height = 90 } -- 60x5 cells at 10x18px

  it('takes the cells the image needs at full size', function()
    assert.equals(60, image.fit_split_size(wide, true, 200, 40, 30, 10, 18))
    assert.equals(5, image.fit_split_size(wide, false, 60, 100, 10, 10, 18))
  end)

  it('measures the image after scaling it into the cross extent', function()
    local big = { source_width = 1000, source_height = 900 }
    -- 25 rows = 450px of 900px: scale 0.5 -> 500px = 50 cols.
    assert.equals(50, image.fit_split_size(big, true, 200, 25, 10, 10, 18))
    -- 50 cols = 500px of 1000px: scale 0.5 -> 450px = 25 rows.
    assert.equals(25, image.fit_split_size(big, false, 100, 50, 5, 10, 18))
  end)

  it('leaves the source window its block and the separator line', function()
    -- room 80, block 30 wide: at most 80 - 30 - 1 = 49 cols.
    assert.equals(49, image.fit_split_size({ source_width = 2000, source_height = 90 }, true, 80, 40, 30, 10, 18))
    -- room 24, block 7 rows: at most 16 rows.
    assert.equals(16, image.fit_split_size({ source_width = 100, source_height = 2000 }, false, 24, 200, 7, 10, 18))
  end)

  it('keeps at least one cell when the block fills the window', function()
    assert.equals(1, image.fit_split_size(wide, true, 30, 40, 40, 10, 18))
  end)
end)

describe('smart_split_direction', function()
  it('opens a horizontal split (preview bottom) for a portrait window', function()
    -- 80x50 cells at 10x18px = 800x900px: taller than wide.
    assert.equals('horizontal', image.smart_split_direction(80, 50, 10, 18))
  end)

  it('opens a vertical split (preview right) for a landscape window', function()
    -- 120x20 cells at 10x18px = 1200x360px: wider than tall.
    assert.equals('vertical', image.smart_split_direction(120, 20, 10, 18))
  end)

  it('compares pixel extents, not raw cell counts', function()
    -- 50x40 cells: more columns than rows, but 500x720px in pixels -> portrait.
    assert.equals('horizontal', image.smart_split_direction(50, 40, 10, 18))
  end)

  it('falls back to default cell metrics when unset', function()
    -- nil cell sizes -> defaults 10x18; 50x40 -> 500x720 -> horizontal.
    assert.equals('horizontal', image.smart_split_direction(50, 40, nil, nil))
  end)
end)

describe('center_in_rect', function()
  it('centers an image that fits without scaling', function()
    -- 40x20 cells = 400x360px; 100x50 image fits at scale 1 -> 10x3 cells.
    local p = image.center_in_rect({ row = 0, col = 0, width = 40, height = 20 },
      { source_width = 100, source_height = 50 }, 10, 18)
    assert.equals(100, p.disp_w)
    assert.equals(50, p.disp_h)
    assert.equals(10, p.width)
    assert.equals(3, p.height)
    assert.equals(15, p.col)  -- (40-10)/2
    assert.equals(8, p.row)   -- (20-3)/2
  end)

  it('scales an oversized image to fit and still centers it', function()
    -- 1000x200 image into 40x20 cells (400x360px): scale 0.4 -> 400x80px -> 40x5.
    local p = image.center_in_rect({ row = 2, col = 4, width = 40, height = 20 },
      { source_width = 1000, source_height = 200 }, 10, 18)
    assert.equals(400, p.disp_w)
    assert.equals(40, p.width)
    assert.equals(5, p.height)
    assert.equals(4, p.col)   -- pad 0 + rect.col
    assert.equals(9, p.row)   -- (20-5)/2 + rect.row(2)
  end)

  it('never produces a sub-1-cell placement on a degenerate rect', function()
    local p = image.center_in_rect({ row = 0, col = 0, width = 1, height = 1 },
      { source_width = 100, source_height = 50 }, 10, 18)
    assert.equals(1, p.width)
    assert.equals(1, p.height)
  end)
end)

-- ---------------------------------------------------------------------------
-- Partially-visible diagram blocks (top fence scrolled above the window).
-- ---------------------------------------------------------------------------

describe('offscreen_anchor_grid_row', function()
  local function scratch_win(lines)
    vim.cmd('new')
    local win = vim.api.nvim_get_current_win()
    local buf = vim.api.nvim_create_buf(false, true)
    local content = {}
    for i = 1, lines do content[i] = 'line ' .. i end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, content)
    vim.api.nvim_win_set_buf(win, buf)
    vim.cmd('resize 6')
    return win, buf
  end

  local function teardown(win, buf)
    pcall(vim.api.nvim_win_close, win, true)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end

  it('returns nil when the anchor is at or below topline', function()
    local win, buf = scratch_win(30)
    vim.api.nvim_win_call(win, function()
      vim.api.nvim_win_set_cursor(win, { 12, 0 })
      vim.fn.winrestview({ topline = 11 })
    end)
    local w = vim.fn.getwininfo(win)[1]
    assert.is_nil(image.offscreen_anchor_grid_row(win, w, 10))  -- row 10 = line 11 = topline
    assert.is_nil(image.offscreen_anchor_grid_row(win, w, 15))  -- below topline
    teardown(win, buf)
  end)

  it('counts plain hidden lines above topline', function()
    local win, buf = scratch_win(30)
    vim.api.nvim_win_call(win, function()
      vim.api.nvim_win_set_cursor(win, { 12, 0 })
      vim.fn.winrestview({ topline = 11 })
    end)
    local w = vim.fn.getwininfo(win)[1]
    -- anchor row 4 (line 5): hidden lines 5..10 = 6 rows above the window top.
    assert.equals((w.winrow - 1) - 6, image.offscreen_anchor_grid_row(win, w, 4))
    teardown(win, buf)
  end)

  it('includes virt_lines below the anchor minus the visible topfill', function()
    local win, buf = scratch_win(30)
    local ns = vim.api.nvim_create_namespace('rendermark_offscreen_test')
    -- 5 virt_lines below row 9 (line 10).
    vim.api.nvim_buf_set_extmark(buf, ns, 9, 0, {
      virt_lines = {
        { { 'v1', '' } }, { { 'v2', '' } }, { { 'v3', '' } }, { { 'v4', '' } }, { { 'v5', '' } },
      },
    })
    vim.api.nvim_win_call(win, function()
      vim.api.nvim_win_set_cursor(win, { 11, 0 })
      vim.fn.winrestview({ topline = 11, topfill = 2 })
    end)
    local w = vim.fn.getwininfo(win)[1]
    -- hidden = line 10 (1) + virt_lines (5) - visible topfill (2) = 4.
    assert.equals((w.winrow - 1) - 4, image.offscreen_anchor_grid_row(win, w, 9))
    teardown(win, buf)
  end)

  it('returns nil for an invalid window', function()
    assert.is_nil(image.offscreen_anchor_grid_row(99999, { topline = 11, winrow = 1 }, 4))
  end)
end)

describe('partially visible diagram block rendering', function()
  local FENCE = 10       -- 0-based row of '```plantuml'
  local FENCE_END = 16   -- 0-based row of closing '```'
  local CELL_W, CELL_H = 10, 18

  -- 100x600 PNG header: taller than the block, so virt_lines are reserved.
  local TALL_PNG = bytes({
    137, 80, 78, 71, 13, 10, 26, 10,  -- signature
    0, 0, 0, 13,                      -- IHDR length
    73, 72, 68, 82,                   -- "IHDR"
    0, 0, 0, 100,                     -- width  = 100
    0, 0, 2, 88,                      -- height = 600
  })

  -- Build a markdown-ish buffer: 10 intro lines, a 7-line plantuml block at
  -- rows FENCE..FENCE_END, then `outro` trailing lines.
  local function make_buf(outro)
    local lines = {}
    for i = 1, FENCE do lines[#lines + 1] = 'intro ' .. i end
    lines[#lines + 1] = '```plantuml'
    lines[#lines + 1] = '@startuml'
    lines[#lines + 1] = 'a -> b'
    lines[#lines + 1] = 'b -> c'
    lines[#lines + 1] = 'c -> d'
    lines[#lines + 1] = '@enduml'
    lines[#lines + 1] = '```'
    for i = 1, outro do lines[#lines + 1] = 'outro ' .. i end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = 'markdown'
    return buf
  end

  -- 1200x100 PNG header: shrunk to text width, shorter than the 7-line block.
  local WIDE_PNG = bytes({
    137, 80, 78, 71, 13, 10, 26, 10,  -- signature
    0, 0, 0, 13,                      -- IHDR length
    73, 72, 68, 82,                   -- "IHDR"
    0, 0, 4, 176,                     -- width  = 1200
    0, 0, 0, 100,                     -- height = 100
  })

  -- Fresh module with a fake neopp.img and a stubbed diagram PNG (`dim` overrides).
  local function setup_e2e(outro, height, dim)
    local old_img = package.loaded['neopp.img']
    local old_store = rawget(_G, '__rendermark_image_backend')
    rawset(_G, '__rendermark_image_backend', nil)
    local img = fresh_image()
    local store = {}
    package.loaded['neopp.img'] = {
      set = function(id, path, opts) store[id] = { path = path, opts = opts } end,
      del = function(id) store[id] = nil end,
      get = function(id) return store[id] end,
    }
    dim = dim or { data = TALL_PNG, w = 100, h = 600 }
    local buf = make_buf(outro)
    local png = tmpfile(dim.data)
    img.collect_diagram_images = function(target, result)
      if target ~= buf then return end
      result[#result + 1] = {
        row = FENCE, col = 0, end_col = 12, path = png, raw_path = png,
        source_width = dim.w, source_height = dim.h,
        source_span_height = FENCE_END - FENCE + 1, diagram = true,
        diagram_end_row = FENCE_END, virtual = false,
      }
    end
    vim.cmd('new')
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    vim.cmd('resize ' .. height)
    local function teardown()
      pcall(vim.api.nvim_win_close, win, true)
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      package.loaded['neopp.img'] = old_img
      rawset(_G, '__rendermark_image_backend', old_store)
    end
    return img, buf, win, store, teardown
  end

  local function scroll(win, topline, topfill)
    vim.api.nvim_win_call(win, function()
      vim.api.nvim_win_set_cursor(win, { topline + 1, 0 })
      vim.fn.winrestview({ topline = topline, topfill = topfill or 0 })
    end)
  end

  local function buf_image(store)
    for id, entry in pairs(store) do
      if id:sub(1, 4) == 'buf:' then return entry end
    end
    return nil
  end

  local function conceal_rows(img, buf)
    local ns = img.ensure_image_namespace()
    local rows = {}
    local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    for _, m in ipairs(marks) do
      if m[4] and m[4].conceal ~= nil then rows[m[2]] = true end
    end
    return rows
  end

  -- Rows dropped from the grid entirely (conceal_lines), not just blanked.
  local function hidden_rows(img, buf)
    local ns = img.ensure_image_namespace()
    local rows = {}
    local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
    for _, m in ipairs(marks) do
      if m[4] and m[4].conceal_lines ~= nil then rows[m[2]] = true end
    end
    return rows
  end

  local function virt_line_count(img, buf, row)
    local ns = img.ensure_image_namespace()
    local n = 0
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      if m[2] == row and m[4] and m[4].virt_lines then n = n + #m[4].virt_lines end
    end
    return n
  end

  it('waits for reservation resync and skips unchanged payloads and decorations', function()
    local img, buf, win, store, teardown = setup_e2e(30, 12)
    scroll(win, 0)
    local old_schedule = vim.schedule
    local scheduled, sets = {}, 0
    local old_set = package.loaded['neopp.img'].set
    package.loaded['neopp.img'].set = function(...)
      sets = sets + 1
      return old_set(...)
    end
    local image_source = debug.getinfo(img._send_images_impl, 'S').source
    -- Redraw can also schedule Tree-sitter work; hold only image resyncs.
    vim.schedule = function(fn)
      if debug.getinfo(fn, 'S').source == image_source then
        scheduled[#scheduled + 1] = fn
      else
        old_schedule(fn)
      end
    end
    local ok, err = pcall(function()
      img.send_images()
      assert.is_nil(buf_image(store))
      assert.is_true(virt_line_count(img, buf, FENCE) > 0)
      assert.equals(1, #scheduled)
      scheduled[1]()
      assert.is_truthy(buf_image(store))
      local initial_sets = sets
      local ns = img.ensure_image_namespace()
      local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
      img.send_images()
      assert.equals(initial_sets, sets)
      assert.equals(1, #scheduled)
      assert.same(marks, vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true }))
    end)
    vim.schedule = old_schedule
    teardown()
    assert.is_true(ok, err)
  end)

  it('hides surplus source rows so the footprint matches the fitted image height', function()
    local img, buf, win, store, teardown =
      setup_e2e(30, 12, { data = WIDE_PNG, w = 1200, h = 100 })
    scroll(win, 0)
    img.send_images(); img.send_images()

    local entry = buf_image(store)
    assert.is_truthy(entry)
    local virt_h = math.ceil(entry.opts.display_height_px / CELL_H)
    local span = FENCE_END - FENCE + 1
    -- Shrunk to the text width, the wide diagram is shorter than its source block.
    assert.is_true(virt_h < span)

    -- The rows past the image bottom are dropped, the ones under it stay.
    local hidden = hidden_rows(img, buf)
    for r = FENCE, FENCE + virt_h - 1 do
      assert.is_nil(hidden[r], 'row ' .. r .. ' should stay on the grid')
    end
    for r = FENCE + virt_h, FENCE_END do
      assert.is_truthy(hidden[r], 'row ' .. r .. ' should be hidden')
    end

    -- Footprint = visible source rows + virt_lines, with no blank padding left.
    local visible = 0
    for r = FENCE, FENCE_END do
      if not hidden[r] then visible = visible + 1 end
    end
    assert.equals(virt_h, visible + virt_line_count(img, buf, FENCE))
    teardown()
  end)

  it('keeps rendering (clipped) when the top fence scrolls above the window', function()
    local img, buf, win, store, teardown = setup_e2e(30, 6)
    scroll(win, FENCE + 3)  -- topline 13: block rows 12..16 visible, fence hidden
    img.send_images()       -- first send reserves virt_lines, skips apply
    img.send_images()       -- second send applies the payload
    local w = vim.fn.getwininfo(win)[1]
    local expected_row = img.offscreen_anchor_grid_row(win, w, FENCE)

    local entry = buf_image(store)
    assert.is_truthy(entry)
    assert.is_truthy(expected_row)
    assert.is_true(expected_row < w.winrow - 1)  -- anchored above the window top
    assert.equals(expected_row, entry.opts.grid_row)
    assert.equals(expected_row * CELL_H, entry.opts.dest_y_px)
    assert.equals((w.winrow - 1) * CELL_H, entry.opts.clip_y_px)
    assert.equals(w.height * CELL_H, entry.opts.clip_height_px)
    -- The window band is sent so the GUI can crop at the window top.
    assert.equals(w.winrow - 1, entry.opts.win_top)
    assert.equals(w.height, entry.opts.win_height)

    -- Every source row of the block stays concealed.
    local rows = conceal_rows(img, buf)
    for r = FENCE, FENCE_END do assert.is_truthy(rows[r], 'row ' .. r .. ' concealed') end

    -- The virt_lines reservation on the fence row survives.
    local ns = img.ensure_image_namespace()
    local reserved = false
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      if m[2] == FENCE and m[4] and m[4].virt_lines then reserved = true end
    end
    assert.is_true(reserved)
    teardown()
  end)

  it('shifts the anchor one grid row per topfill step through the virt_lines', function()
    local img, _, win, store, teardown = setup_e2e(30, 6)
    scroll(win, FENCE + 2)  -- topline right below the fence's virt_lines
    img.send_images(); img.send_images()
    local a = buf_image(store)
    assert.is_truthy(a)
    local row_a = a.opts.grid_row

    scroll(win, FENCE + 2, 1)
    local applied_fill = vim.api.nvim_win_call(win, function()
      return vim.fn.winsaveview().topfill
    end)
    assert.equals(1, applied_fill)
    img.send_images()
    local b = buf_image(store)
    assert.is_truthy(b)
    assert.equals(row_a + 1, b.opts.grid_row)
    teardown()
  end)

  it('still renders clipped to the window when the block is cut at the bottom', function()
    local img, _, win, store, teardown = setup_e2e(30, 4)
    scroll(win, FENCE - 1)  -- fence visible near the bottom of a 4-row window
    img.send_images(); img.send_images()
    local w = vim.fn.getwininfo(win)[1]
    local entry = buf_image(store)
    assert.is_truthy(entry)
    assert.is_true(entry.opts.grid_row >= w.winrow - 1)  -- on-screen anchor
    assert.equals(w.height * CELL_H, entry.opts.clip_height_px)
    -- Window band is sent for on-screen anchors too, not only offscreen ones.
    assert.equals(w.winrow - 1, entry.opts.win_top)
    assert.equals(w.height, entry.opts.win_height)
    teardown()
  end)

  it('emits nothing once the block is fully scrolled past the margin', function()
    local img, buf, win, store, teardown = setup_e2e(60, 6)
    scroll(win, FENCE_END + 1 + 30 + 5)  -- beyond span and max_rows margins
    img.send_images(); img.send_images()
    assert.is_nil(buf_image(store))
    local rows = conceal_rows(img, buf)
    for r = FENCE, FENCE_END do assert.is_nil(rows[r]) end
    teardown()
  end)

  it('emits nothing for an image link fully scrolled past the margin', function()
    local old_img = package.loaded['neopp.img']
    local old_store = rawget(_G, '__rendermark_image_backend')
    rawset(_G, '__rendermark_image_backend', nil)
    local img = fresh_image()
    local store = {}
    package.loaded['neopp.img'] = {
      set = function(id, path, opts) store[id] = { path = path, opts = opts } end,
      del = function(id) store[id] = nil end,
    }
    local png = tmpfile(PNG)
    local lines = { 'intro', '![alt](' .. png .. ')' }
    for i = 1, 70 do lines[#lines + 1] = 'outro ' .. i end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = 'markdown'
    vim.cmd('new')
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    vim.cmd('resize 6')
    vim.api.nvim_win_call(win, function()
      vim.api.nvim_win_set_cursor(win, { 51, 0 })
      vim.fn.winrestview({ topline = 50 })
    end)
    img.send_images(); img.send_images()
    local found = false
    for id in pairs(store) do
      if id:sub(1, 4) == 'buf:' then found = true end
    end
    assert.is_false(found)
    local ns = img.ensure_image_namespace()
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      assert.is_nil(m[4].virt_lines, 'no reservation should remain past the margin')
    end
    pcall(vim.api.nvim_win_close, win, true)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    package.loaded['neopp.img'] = old_img
    rawset(_G, '__rendermark_image_backend', old_store)
  end)
end)

describe('partially visible inline image link rendering', function()
  local IMG = 5          -- 0-based row of the image link line
  local CELL_H = 18

  -- 100x600 PNG header: a tall image with a window-sized viewport.
  local TALL_PNG = bytes({
    137, 80, 78, 71, 13, 10, 26, 10,  -- signature
    0, 0, 0, 13,                      -- IHDR length
    73, 72, 68, 82,                   -- "IHDR"
    0, 0, 0, 100,                     -- width  = 100
    0, 0, 2, 88,                      -- height = 600
  })

  -- Fresh module with a fake neopp.img; one image link in a `height`-row split.
  local function setup_e2e(outro, height)
    local old_img = package.loaded['neopp.img']
    local old_store = rawget(_G, '__rendermark_image_backend')
    rawset(_G, '__rendermark_image_backend', nil)
    local img = fresh_image()
    local store = {}
    package.loaded['neopp.img'] = {
      set = function(id, path, opts) store[id] = { path = path, opts = opts } end,
      del = function(id) store[id] = nil end,
      get = function(id) return store[id] end,
    }
    local png = tmpfile(TALL_PNG)
    local lines = {}
    for i = 1, IMG do lines[#lines + 1] = 'intro ' .. i end
    lines[#lines + 1] = '![alt](' .. png .. ')'
    for i = 1, outro do lines[#lines + 1] = 'outro ' .. i end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = 'markdown'
    vim.cmd('new')
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    vim.cmd('resize ' .. height)
    local function teardown()
      pcall(vim.api.nvim_win_close, win, true)
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
      package.loaded['neopp.img'] = old_img
      rawset(_G, '__rendermark_image_backend', old_store)
    end
    return img, buf, win, store, teardown
  end

  local function scroll(win, topline, topfill)
    vim.api.nvim_win_call(win, function()
      vim.api.nvim_win_set_cursor(win, { topline + 1, 0 })
      vim.fn.winrestview({ topline = topline, topfill = topfill or 0 })
    end)
  end

  local function buf_image(store)
    for id, entry in pairs(store) do
      if id:sub(1, 4) == 'buf:' then return entry end
    end
    return nil
  end

  local function reservation_mark(img, buf)
    local ns = img.ensure_image_namespace()
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
      if m[2] == IMG and m[4].virt_lines then return m end
    end
    return nil
  end

  it('keeps the reservation but emits nothing when the bounded viewport scrolls fully above the window', function()
    local img, buf, win, store, teardown = setup_e2e(40, 6)
    scroll(win, IMG + 2)    -- topline right below the link line
    img.send_images()       -- first send reserves virt_lines, skips apply
    img.send_images()       -- second send applies the payload
    local entry = buf_image(store)
    assert.is_nil(entry)

    -- The reservation survives, keeping topfill valid for C-e/C-y.
    local mark = reservation_mark(img, buf)
    assert.is_truthy(mark)
    assert.equals(vim.api.nvim_win_get_height(win) - 1, #mark[4].virt_lines)
    teardown()
  end)

  it('clips a partially visible viewport to its remaining filler rows', function()
    local img, _, win, store, teardown = setup_e2e(40, 6)
    scroll(win, IMG + 2)
    img.send_images(); img.send_images()
    local a = buf_image(store)
    assert.is_nil(a)

    scroll(win, IMG + 2, 1)
    local applied_fill = vim.api.nvim_win_call(win, function()
      return vim.fn.winsaveview().topfill
    end)
    assert.equals(1, applied_fill)
    img.send_images()
    local b = buf_image(store)
    assert.is_truthy(b)
    assert.equals(CELL_H, b.opts.clip_height_px)
    local row_b = b.opts.grid_row
    scroll(win, IMG + 2, 2)
    img.send_images()
    local c = buf_image(store)
    assert.equals(row_b + 1, c.opts.grid_row)
    assert.equals(2 * CELL_H, c.opts.clip_height_px)
    teardown()
  end)
end)

describe('get_layout_sig topfill', function()
  it('changes when only topfill differs', function()
    local img = fresh_image()
    local buf = vim.api.nvim_create_buf(false, true)
    local lines = {}
    for i = 1, 30 do lines[i] = 'line ' .. i end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    local ns = vim.api.nvim_create_namespace('rendermark_sig_test')
    vim.api.nvim_buf_set_extmark(buf, ns, 9, 0, {
      virt_lines = { { { 'v1', '' } }, { { 'v2', '' } }, { { 'v3', '' } } },
    })
    vim.cmd('new')
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
    vim.cmd('resize 6')
    vim.api.nvim_win_call(win, function()
      vim.api.nvim_win_set_cursor(win, { 11, 0 })
      vim.fn.winrestview({ topline = 11, topfill = 0 })
    end)
    local sig_a = img.get_layout_sig()
    vim.api.nvim_win_call(win, function()
      vim.fn.winrestview({ topline = 11, topfill = 2 })
    end)
    local sig_b = img.get_layout_sig()
    assert.are_not.equals(sig_a, sig_b)
    pcall(vim.api.nvim_win_close, win, true)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)
end)

describe('get_layout_sync_sig', function()
  it('is empty without a markdown window in the tab', function()
    local img = fresh_image()
    vim.cmd('tabnew')
    vim.bo.filetype = 'lua'
    assert.equals('', img.get_layout_sync_sig())
    vim.cmd('tabclose!')
  end)

  it('tracks foreign extmarks on image-link rows only', function()
    local img = fresh_image()
    vim.cmd('tabnew')
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].filetype = 'markdown'
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'prose', '![a](a.png)', 'more prose' })
    local ns = vim.api.nvim_create_namespace('rendermark_sync_sig_test')
    local base = img.get_layout_sync_sig()

    vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_col = 2, conceal = '' })
    assert.equals(base, img.get_layout_sync_sig())

    vim.api.nvim_buf_set_extmark(buf, ns, 1, 0, { end_col = 2, conceal = '' })
    assert.are_not.equals(base, img.get_layout_sync_sig())
    vim.cmd('tabclose!')
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end)
end)

describe('same buffer in multiple windows', function()
  local FENCE = 10
  local FENCE_END = 16

  local TALL_PNG = bytes({
    137, 80, 78, 71, 13, 10, 26, 10,
    0, 0, 0, 13,
    73, 72, 68, 82,
    0, 0, 0, 100,
    0, 0, 2, 88,   -- height = 600
  })

  local function make_buf()
    local lines = {}
    for i = 1, FENCE do lines[#lines + 1] = 'intro ' .. i end
    lines[#lines + 1] = '```plantuml'
    lines[#lines + 1] = '@startuml'
    lines[#lines + 1] = 'a -> b'
    lines[#lines + 1] = 'b -> c'
    lines[#lines + 1] = 'c -> d'
    lines[#lines + 1] = '@enduml'
    lines[#lines + 1] = '```'
    for i = 1, 30 do lines[#lines + 1] = 'outro ' .. i end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = 'markdown'
    return buf
  end

  it('draws the image once per window (distinct per-window ids)', function()
    local old_img = package.loaded['neopp.img']
    local old_store = rawget(_G, '__rendermark_image_backend')
    rawset(_G, '__rendermark_image_backend', nil)
    local img = fresh_image()
    local store = {}
    package.loaded['neopp.img'] = {
      set = function(id, path, opts) store[id] = { path = path, opts = opts } end,
      del = function(id) store[id] = nil end,
      get = function(id) return store[id] end,
    }
    local buf = make_buf()
    local png = tmpfile(TALL_PNG)
    img.collect_diagram_images = function(target, result)
      if target ~= buf then return end
      result[#result + 1] = {
        row = FENCE, col = 0, end_col = 12, path = png, raw_path = png,
        source_width = 100, source_height = 600,
        source_span_height = FENCE_END - FENCE + 1, diagram = true,
        diagram_end_row = FENCE_END, virtual = false,
      }
    end

    -- Two windows, both showing the SAME buffer, both with the block visible.
    vim.cmd('new')
    local win1 = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win1, buf)
    vim.cmd('resize 15')
    vim.cmd('vsplit')
    local win2 = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win2, buf)

    img.send_images()  -- first send reserves virt_lines, skips apply
    img.send_images()  -- second send applies the payload

    -- One placement per window, not per buffer.
    local ids = {}
    for id in pairs(store) do
      if id:sub(1, 4) == 'buf:' then ids[#ids + 1] = id end
    end
    assert.equals(2, #ids)
    assert.are_not.equals(ids[1], ids[2])

    pcall(vim.api.nvim_win_close, win2, true)
    pcall(vim.api.nvim_win_close, win1, true)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    package.loaded['neopp.img'] = old_img
    rawset(_G, '__rendermark_image_backend', old_store)
  end)
end)

describe('preview_active (show/hide state machine)', function()
  it('follows the configured auto flag when no override is set', function()
    local img = fresh_image()
    img.setup({ diagram = { preview = { auto = true } } })
    assert.is_true(img.preview_active())

    img = fresh_image()
    img.setup({ diagram = { preview = { auto = false } } })
    assert.is_false(img.preview_active())
  end)

  it('lets an explicit Show/Hide override win over auto', function()
    local img = fresh_image()
    img.setup({ diagram = { preview = { auto = false } } })
    img._preview_user = true   -- :RendermarkPreviewShow
    assert.is_true(img.preview_active())
    img._preview_user = false  -- :RendermarkPreviewHide
    assert.is_false(img.preview_active())
    img._preview_user = nil    -- back to following config
    assert.is_false(img.preview_active())
  end)
end)

describe('diagram item cache', function()
  it('asks the provider once per changedtick and once per refresh', function()
    local img = fresh_image()
    local src = H.fence_source()
    img.set_diagram_source(src)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '```plantuml', 'a -> b', '```' })
    assert.equals(1, #img.diagram_items(buf))
    assert.equals(3, img.diagram_block_span(buf, 1))
    img.diagram_items(buf)
    assert.equals(1, src.item_calls)
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { 'b -> c', 'c -> d' })
    assert.equals(4, img.diagram_block_span(buf, 2))
    assert.equals(2, src.item_calls)
    img.refresh(buf)
    img.diagram_items(buf)
    assert.equals(3, src.item_calls)
    img.diagram_cleanup_buf(buf)
    img.diagram_items(buf)
    assert.equals(4, src.item_calls)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it('gives no block span outside the provider items', function()
    local img = fresh_image()
    img.set_diagram_source(H.fence_source())
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'intro', '```plantuml', 'a -> b', '```' })
    assert.is_nil(img.diagram_block_span(buf, 0))
    assert.equals(3, img.diagram_block_span(buf, 3))
    img.clear_diagram_source()
    assert.is_nil(img.diagram_block_span(buf, 3))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it('does not query block spans for decoration text without image links', function()
    local img = fresh_image()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = 'markdown'
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'text' })
    local ns = vim.api.nvim_create_namespace('diagram-height-query-test')
    vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = { { '•', 'Comment' } } })
    local calls = 0
    img.diagram_block_span = function() calls = calls + 1; return 3 end
    assert.equals(0, #img.collect_markdown_images(buf, 0, 1))
    assert.equals(0, calls)
    vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = { { '![diagram](/tmp/missing-diagram.png)', 'Comment' } } })
    local images = img.collect_markdown_images(buf, 0, 1)
    assert.equals(1, calls)
    assert.equals(3, images[1].source_span_height)
    img.diagram_cleanup_buf(buf)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)
