-- Literal ranges and reference links, indexed once per changedtick and
-- built only when a scanned line holds an image candidate.
local M = {}
local html = require('nvim_config.rendermark.html')

local cache = {}

function M.escaped(text, col)
  local first = col
  while first > 1 and text:byte(first - 1) == 92 do first = first - 1 end
  return (col - first) % 2 == 1
end

function M.unescape(text)
  return (text:gsub('\\(%p)', '%1'))
end

function M.closing(text, from, delimiter)
  while true do
    local at = text:find(delimiter, from, true)
    if not at or not M.escaped(text, at) then return at end
    from = at + 1
  end
end

function M.bracket_end(text, start)
  local depth, at = 1, start + 1
  while true do
    at = text:find('[%[%]]', at)
    if not at then return nil end
    if not M.escaped(text, at) then
      depth = depth + (text:byte(at) == 91 and 1 or -1)
      if depth == 0 then return at end
    end
    at = at + 1
  end
end

function M.title_end(text, start)
  local opener = text:sub(start, start)
  local finish = M.closing(text, start + 1, opener == '(' and ')' or opener)
  if opener == '(' then
    local inner = M.closing(text, start + 1, '(')
    if inner and finish and inner < finish then return nil end
  end
  return finish
end

function M.normalize_label(label)
  label = vim.trim(M.unescape(label)):gsub('%s+', ' ')
  if label:find('[\128-\255]') then return vim.fn.tolower(label) end
  return label:lower()
end

-- Destination of a one-line reference definition, or nil. At most 3 leading
-- spaces, optional "title" / 'title' / (title) after the destination.
local function definition(line)
  local start = line:match('^ ? ? ?()%[')
  if not start then return nil end
  local close = M.bracket_end(line, start)
  if not close or line:sub(close + 1, close + 1) ~= ':' then return nil end
  local label = line:sub(start + 1, close - 1)
  if label:sub(1, 1) == '^' or not label:find('%S') then return nil end
  local rest = vim.trim(line:sub(close + 2))
  local dest, tail
  local finish = rest:sub(1, 1) == '<' and M.closing(rest, 2, '>')
  if finish then dest, tail = rest:sub(2, finish - 1), rest:sub(finish + 1) end
  if not dest then dest, tail = rest:match('^(%S+)(.*)$') end
  if not dest or dest == '' then return nil end
  if tail ~= '' then
    local at = tail:match([=[^%s+()["'(]]=])
    if not at or M.title_end(tail, at) ~= #tail then return nil end
  end
  return M.normalize_label(label), M.unescape(dest)
end

-- Opening/closing fence of `line`: char, run length and the rest of the line.
local function fence(line)
  if not (line:find('```', 1, true) or line:find('~~~', 1, true)) then return nil end
  local run, rest = line:match('^[ \t>]*(```+)(.*)$')
  if run and rest:find('`', 1, true) then run = nil end -- an info string has no backticks
  if not run then run, rest = line:match('^[ \t>]*(~~~+)(.*)$') end
  if not run then return nil end
  return run:sub(1, 1), #run, rest
end

local block_query, inline_query

local function index_inline(parser, buf, lines, index)
  if not inline_query then
    if not pcall(vim.treesitter.language.add, 'markdown_inline') then return end
    inline_query = vim.treesitter.query.parse('markdown_inline', '[(code_span) (image (link_label))] @inline')
  end
  parser:parse(true)
  parser:for_each_tree(function(tree, language)
    if language:lang() ~= 'markdown_inline' then return end
    for _, node in inline_query:iter_captures(tree:root(), buf) do
      local first, col, last, finish = node:range()
      if first < last then
        if node:type() == 'image' then
          local label = node:named_child(1)
          index.continuations[first] = {
            col = col, label = vim.treesitter.get_node_text(label, buf):sub(2, -2),
            end_row = last, end_col = finish,
          }
        else
          for row = first, last do
            local spans = index.protected[row] or {}
            spans[#spans + 1] = { row == first and col + 1 or 1, row == last and finish or #lines[row + 1] }
            index.protected[row] = spans
          end
        end
      end
    end
  end)
end

-- `<img …>` tags that start on `row` or below in the same block and span several
-- lines. Quote markers inside the block are not part of the tag.
local function index_img_tags(root, lines, row, index, seen)
  local col = lines[row + 1]:find('<', 1, true) - 1
  local node = root:named_descendant_for_range(row, col, row, col + 1)
  while node and node:type() ~= 'paragraph' and node:type() ~= 'html_block' do node = node:parent() end
  if not node or seen[node:id()] then return end
  seen[node:id()] = true
  local first, start, last, finish = node:range()
  if finish == 0 then last = last - 1 end
  local _, quotes = lines[first + 1]:sub(1, start):gsub('>', '')
  local parts, offsets, size = {}, {}, 0
  for r = first, last do
    local line, from = lines[r + 1], 1
    for _ = 1, quotes do from = line:match('^%s*> ?()', from) or from end
    parts[#parts + 1] = line:sub(from)
    offsets[#offsets + 1] = { row = r, first = size + 1, stripped = from - 1 }
    size = size + #line - from + 2
  end
  local function position(byte)
    for i = #offsets, 1, -1 do
      local o = offsets[i]
      if byte >= o.first then return o.row, byte - o.first + o.stripped end
    end
  end
  local scan = require('nvim_config.rendermark.image.scan')
  for _, link in ipairs(scan.img_tags(table.concat(parts, '\n'), node:type() == 'paragraph')) do
    local first_row, first_col = position(link[1])
    local last_row, last_col = position(link[2])
    if first_row < last_row then
      index.continuations[first_row] = {
        col = first_col, end_row = last_row, end_col = last_col + 1, src = link[3], meta = link[5],
        -- The picture may cover all rows of the tag unless text follows it.
        span = not lines[last_row + 1]:find('%S', last_col + 2) and last_row - first_row + 1 or nil,
      }
      -- Attribute text is not Markdown. The opening `<` stays scannable.
      for r = first_row, last_row do
        local spans = index.protected[r] or {}
        spans[#spans + 1] = { r == first_row and first_col + 2 or 1, r == last_row and last_col + 1 or #lines[r + 1] }
        index.protected[r] = spans
      end
    end
  end
end

local function document_syntax(buf, lines, index)
  local ok, parser = pcall(vim.treesitter.get_parser, buf, 'markdown')
  if not ok or not parser then return nil end
  block_query = block_query or vim.treesitter.query.parse('markdown', [[
    [(fenced_code_block) (indented_code_block) (html_block) (link_reference_definition)] @block
  ]])
  local defs = {}
  local tree = parser:parse()[1]
  for _, node in block_query:iter_captures(tree:root(), buf) do
    local first, col = node:range()
    local kind = node:type()
    if kind == 'link_reference_definition' then
      local label, destination
      for child in node:iter_children() do
        if child:type() == 'link_label' then label = child end
        if child:type() == 'link_destination' then destination = child end
      end
      if label and destination then
        local key = vim.treesitter.get_node_text(label, buf):sub(2, -2)
        local path = vim.treesitter.get_node_text(destination, buf)
        path = path:match('^<(.*)>$') or path
        if key:sub(1, 1) ~= '^' and path ~= '' then
          defs[first] = { M.normalize_label(key), M.unescape(path) }
        end
      end
    else
      local last = html.block_end(buf, node)
      if kind == 'html_block' then
        local opening = lines[first + 1]:sub(col + 1):lower()
        if opening:match('^<!%-%-') or opening:match('^<pre[%s>]') then
          index.fences[#index.fences + 1] = { first, last }
        else
          for row = first, last do index.html_rows[row] = true end
        end
      else
        index.fences[#index.fences + 1] = { first, last }
      end
    end
  end
  -- Single-line links and code use the text scanner. Parse inline trees only
  -- when code spans or reference labels could span several source lines.
  for i, line in ipairs(lines) do
    if (line:find('`', 1, true) or (line:find('![', 1, true) and line:find('%]%[[^%]]*$')))
        and not index.html_rows[i - 1] and not M.in_fence(index, i - 1) then
      index_inline(parser, buf, lines, index)
      break
    end
  end
  local open_img_tag, seen = require('nvim_config.rendermark.image.scan').open_img_tag, {}
  for i, line in ipairs(lines) do
    if open_img_tag(line) and not M.in_fence(index, i - 1) then
      index_img_tags(tree:root(), lines, i - 1, index, seen)
    end
  end
  return defs
end

local function build(buf, tick)
  local open_img_tag = require('nvim_config.rendermark.image.scan').open_img_tag
  local index = { tick = tick, fences = {}, defs = {}, html_rows = {}, protected = {}, continuations = {} }
  local ok, lines = pcall(vim.api.nvim_buf_get_lines, buf, 0, -1, false)
  if not ok then return index end
  local open, needs_parser
  for i, line in ipairs(lines) do
    local ch, len, rest = fence(line)
    if open then
      if ch == open.ch and len >= open.len and rest:find('^%s*$') then
        index.fences[#index.fences + 1] = { open.row, i - 1 }
        open = nil
      end
    elseif ch then
      open = { ch = ch, len = len, row = i - 1 }
    else
      local has_image = line:find('![', 1, true)
        or (line:find('<', 1, true) and line:find('<[iI][mM][gG][%s/>]'))
      -- The line scanner handles ordinary fences and definitions. Consult
      -- the document parser for syntax whose meaning depends on its container
      -- or adjacent lines.
      if not needs_parser then
        needs_parser = line:find('<!--', 1, true) or (line:find('<', 1, true) and line:find('<[pP][rR][eE][%s>]'))
          or line:find('`', 1, true) or line:find('~~~', 1, true)
          or (has_image and (line:find('^    ') or line:find('^ *	') or line:find('%]%[[^%]]*$')))
          or open_img_tag(line)
          or line:find('^%s*>.*%]:') or line:find('^ ? ? ?%[.*%]:%s*$')
      end
      if line:find(']:', 1, true) then
        local label, dest = definition(line)
        if label and index.defs[label] == nil then index.defs[label] = dest end
      end
    end
  end
  if open then index.fences[#index.fences + 1] = { open.row, #lines - 1 } end
  if not needs_parser then return index end

  local parsed = { tick = tick, fences = {}, defs = {}, html_rows = {}, protected = {}, continuations = {} }
  local defs = document_syntax(buf, lines, parsed)
  if not defs then return index end
  for i, line in ipairs(lines) do
    local row = i - 1
    local def = defs[row]
    local label, dest
    if def then
      label, dest = def[1], def[2]
    elseif line:find(']:', 1, true) and not parsed.html_rows[row]
        and not parsed.protected[row] and not M.in_fence(parsed, row) then
      -- Retain ordinary one-line definitions directly after a paragraph.
      label, dest = definition(line)
    end
    if label and parsed.defs[label] == nil then parsed.defs[label] = dest end
  end
  return parsed
end

function M.get(buf)
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  local cached = cache[buf]
  if cached and cached.tick == tick then return cached end
  cached = build(buf, tick)
  cache[buf] = cached
  return cached
end

-- The image spanning several lines that holds the position: its first row and
-- column, or nil.
function M.continuation_start(index, row, col)
  for first, item in pairs(index.continuations) do
    if row > first and (row < item.end_row or (row == item.end_row and col < item.end_col)) then
      return first, item.col
    end
  end
end

-- Whether 0-based `row` lies on or between the fence lines of a code block.
function M.in_fence(index, row)
  local fences = index.fences
  local lo, hi = 1, #fences
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local f = fences[mid]
    if row < f[1] then
      hi = mid - 1
    elseif row > f[2] then
      lo = mid + 1
    else
      return true
    end
  end
  return false
end

function M.forget(buf)
  cache[buf] = nil
end

return M
