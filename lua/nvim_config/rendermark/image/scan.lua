local M = {}
local docindex = require('nvim_config.rendermark.image.docindex')
local wikisearch = require('nvim_config.rendermark.image.wikisearch')

-- Prefix test, not equality with ':p': on Windows ':p' normalizes slashes.
function M.is_absolute_path(path, is_windows)
  if is_windows then
    return path:match('^%a:[/\\]') ~= nil or path:match('^[/\\]') ~= nil
  end
  return path:sub(1, 1) == '/'
end

local function percent_decode(s)
  return (s:gsub('%%(%x%x)', function(hex) return string.char(tonumber(hex, 16)) end))
end

-- `~` and `~/…` (vim.fn.expand would also glob '?' and '#').
local function expand_home(path)
  if path:find('^~[/\\]') or path == '~' then
    local home = vim.uv.os_homedir()
    if home then return home .. path:sub(2) end
  elseif path:find('^%$') then
    return vim.fn.expand(path)
  end
  return path
end

local function absolutize(buf, path)
  path = expand_home(path)
  if M.is_absolute_path(path, vim.fn.has('win32') == 1) then
    return vim.fn.fnamemodify(path, ':p')
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local base = name ~= '' and vim.fn.fnamemodify(name, ':p:h') or vim.fn.getcwd()
  return vim.fn.fnamemodify(base .. '/' .. path, ':p')
end

-- Absolute file path of a markdown image destination, nil for empty or remote
-- (`scheme://`) ones. `<…>` wrapping is dropped. '?query', '#anchor' and
-- '%xx' escapes (%20 included) are not part of the file name, but a file that
-- really has such characters wins: the as-written name is tried first and the
-- others only when it does not exist.
function M.resolve_image_path(buf, raw_path)
  raw_path = raw_path:match('^<(.*)>$') or raw_path
  if raw_path == '' or raw_path:match('^//[^/]') or raw_path:match('^%a[%w+.-]*://') or raw_path:match('^[dD][aA][tT][aA]:') then return nil end
  local seen, variants = {}, {}
  local function add(path)
    if not seen[path] then seen[path] = true; variants[#variants + 1] = path end
  end
  local bare = raw_path:match('^[^?#]+') or raw_path
  add(raw_path)
  add(bare)
  add(percent_decode(raw_path))
  add(percent_decode(bare))
  -- Most likely intent when nothing exists: no query/anchor, escapes decoded.
  local best = variants[#variants]
  if #variants == 1 then return absolutize(buf, best) end
  for _, variant in ipairs(variants) do
    local path = absolutize(buf, variant)
    if vim.uv.fs_stat(path) then return path end
  end
  return absolutize(buf, best)
end

-- `path` is the resolved file; `failure` ('ambiguous', 'not_found') short-cuts the
-- file checks for a wiki name the project search could not settle. `extra.want_*`
-- are the sizes (CSS px) the author asked for in `width=`/`height=`/`|300`.
local function add_markdown_image_link(deps, row0, col0, end_col, raw, result, extra, path, failure)
  local item = {
    row = row0,
    col = col0,
    end_col = end_col,
    raw_path = raw,
    path = path,
  }
  if extra then
    for k, v in pairs(extra) do item[k] = v end
  end
  item.source_span_height = math.max(1, tonumber(item.source_span_height) or 1)

  if failure or vim.fn.filereadable(path) ~= 1 then
    item.error = failure or 'not_found'
    result[#result + 1] = item
    return
  end

  local size = deps.read_image_size(path)
  if size and size.width and size.height and size.width > 0 and size.height > 0 then
    item.source_width = size.width
    item.source_height = size.height
    -- Only the width steers the size (the file's ratio is kept); a lone height
    -- becomes the width of that height.
    local want = item.want_width or (item.want_height and item.want_height * size.width / size.height)
    if want and want > 0 then item.native_width = want end
  else
    item.error = 'unsupported'
  end
  result[#result + 1] = item
end

-- File of a wiki image embed. A target with a folder part is relative to the
-- document like any path. A bare name is looked for in the document folder,
-- then by name under the project root (`wikisearch`, asynchronous and cached).
-- Returns path, or path + a failure ('not_found', 'ambiguous'), or nil while the
-- search is still running (nothing is drawn; the buffer refreshes when done) and
-- nil, nil for a remote target.
function M.resolve_wiki_image(buf, target)
  if target:find('[/\\]') then
    local path = M.resolve_image_path(buf, target)
    return path
  end
  local decoded = percent_decode(target)
  local path = absolutize(buf, target)
  local decoded_path = absolutize(buf, decoded)
  if vim.fn.filereadable(path) == 1 then return path end
  if decoded ~= target and vim.fn.filereadable(decoded_path) == 1 then return decoded_path end
  local dir = vim.fn.fnamemodify(path, ':h')
  local found = wikisearch.lookup(buf, dir, target)
  if not found then return nil, 'pending' end
  if found.error == 'not_found' and decoded ~= target then
    found = wikisearch.lookup(buf, dir, decoded)
    if not found then return nil, 'pending' end
  end
  if found.path then return found.path end
  return decoded_path, found.error
end

-- Byte ranges { first, last } (1-based, inclusive) of inline code spans.
local function code_spans(text)
  local spans, ticks = {}, {}
  local next_tick, last = {}, {}
  for pos, run in text:gmatch('()(`+)') do
    ticks[#ticks + 1] = { pos = pos, len = #run }
  end
  for i = #ticks, 1, -1 do
    next_tick[i] = last[ticks[i].len]
    last[ticks[i].len] = i
  end
  local i = 1
  while i <= #ticks do
    local tick = ticks[i]
    local escaped = docindex.escaped(text, tick.pos)
    local close = next_tick[i]
    if escaped then
      close = last[tick.len - 1]
      -- An escaped first backtick leaves the rest of its run eligible.
      while close and close <= i do close = next_tick[close] end
    end
    if close then
      spans[#spans + 1] = { tick.pos + (escaped and 1 or 0), ticks[close].pos + ticks[close].len - 1 }
      i = close + 1
    else
      i = i + 1
    end
  end
  return spans
end

local function in_code_span(spans, pos)
  for _, span in ipairs(spans) do
    if pos >= span[1] and pos <= span[2] then return true end
  end
  return false
end

-- Destination of an inline link; `pos` is just after the '('. Accepts
-- `path`, `<path with spaces>`, balanced parentheses in a bare path and an
-- optional "title" / 'title' / (title). Returns the raw destination and the
-- index of the closing ')', or nil.
local function inline_destination(text, pos)
  pos = text:find('[^ \t]', pos) or #text + 1
  local raw
  if text:sub(pos, pos) == '<' then
    local close = docindex.closing(text, pos + 1, '>')
    if not close then return nil end
    raw, pos = text:sub(pos + 1, close - 1), close + 1
  else
    local depth, i = 0, pos
    while i <= #text do
      local c = text:byte(i)
      if c == 32 or c == 9 then break end
      if c == 92 and text:sub(i + 1, i + 1):match('%p') then
        i = i + 1
      elseif c == 40 then
        depth = depth + 1
      elseif c == 41 then
        if depth == 0 then break end
        depth = depth - 1
      end
      i = i + 1
    end
    raw, pos = text:sub(pos, i - 1), i
  end
  if raw == '' then return nil end
  local after = text:find('[^ \t]', pos) or #text + 1
  local opener = text:sub(after, after)
  if after > pos and (opener == '"' or opener == "'" or opener == '(') then
    local close = docindex.title_end(text, after)
    if not close then return nil end
    pos = text:find('[^ \t]', close + 1) or #text + 1
  else
    pos = after
  end
  if text:sub(pos, pos) ~= ')' then return nil end
  return docindex.unescape(raw), pos
end

-- Whether a line may hold an image at all: `![` covers markdown, reference and
-- wiki (`![[`) images; `<img` is the HTML form. Plain finds first, because the
-- pattern alone tries a match at every byte.
local function has_image_candidate(text)
  return text:find('![', 1, true) ~= nil
    or (text:find('<', 1, true) ~= nil and (text:find('<[iI][mM][gG][%s/>]') or text:find('<[iI][mM][gG]$')) ~= nil)
end

M.has_image_candidate = has_image_candidate

-- `![[target|options]]` wiki embeds of images as { s, e, target, nil, meta }.
-- The `#heading` part is dropped, `|300` and `|300x200` are the width (and
-- height), any other `|text` is an alias. Non-image targets (`![[note]]`,
-- `![[x.pdf]]`) are not images.
local function wiki_links(text, links)
  local at = 1
  while true do
    local s = text:find('![[', at, true)
    if not s then break end
    local close = text:find(']]', s + 3, true)
    if not close then break end
    local nested = text:find('![[', s + 3, true)
    if nested and nested < close then
      at = nested
      goto continue_wiki
    end
    local parts = vim.split(text:sub(s + 3, close - 1), '\\?|')
    local target = vim.trim(parts[1]:match('^[^#]*')):gsub('^<(.*)>$', '%1')
    if target ~= '' and not target:find('[%[%]]') and wikisearch.is_image_name(target) then
      local meta = { wiki = true }
      for i = 2, #parts do
        local w, h = vim.trim(parts[i]):match('^(%d+)x?(%d*)$')
        if w then
          meta.want_width, meta.want_height = tonumber(w), tonumber(h)
          break
        end
      end
      links[#links + 1] = { s, close + 1, target, nil, meta }
    end
    at = close + 2
    ::continue_wiki::
  end
end

local ENTITIES = { amp = '&', lt = '<', gt = '>', quot = '"', apos = "'" }

local function decode_entities(value)
  return (value:gsub('&(#?[%w]+);', function(entity)
    local decimal = entity:match('^#(%d+)$')
    local hex = entity:match('^#[xX](%x+)$')
    local n = decimal and tonumber(decimal) or hex and tonumber(hex, 16)
    if not n then return ENTITIES[entity] end
    if n == 0 or n > 0x10ffff or (n >= 0xd800 and n <= 0xdfff) then return '�' end
    return vim.fn.nr2char(n)
  end))
end

-- Attributes of the `<img …>` tag starting at `s` (lower-cased names) and the
-- index of its closing '>', or nil when the tag does not close on this line.
local function html_tag(text, i)
  local attrs = {}
  while true do
    i = text:find('%S', i)
    if not i then return nil end
    local c = text:sub(i, i)
    if c == '>' then return attrs, i end
    if c == '/' then
      if text:sub(i + 1, i + 1) == '>' then return attrs, i + 1 end
      i = i + 1
    else
      local name, after = text:match('^([^%s=/>"\']+)()', i)
      if not name then return nil end
      local value = ''
      local eq = text:match('^%s*=%s*()', after)
      if eq then
        local quote = text:sub(eq, eq)
        if quote == '"' or quote == "'" then
          local stop = text:find(quote, eq + 1, true)
          if not stop then return nil end
          value, i = text:sub(eq + 1, stop - 1), stop + 1
        else
          local bare, stop = text:match('^([^%s>]*)()', eq)
          value, i = bare, stop
        end
      else
        i = after
      end
      name = name:lower()
      if attrs[name] == nil then attrs[name] = value end
    end
  end
end

-- A CSS pixel size: `300` or `300px` (percentages and other units are ignored).
local function css_pixels(value)
  if not value then return nil end
  value = vim.trim(value)
  return tonumber(value:match('^(%d+)$') or value:match('^(%d+)%s*[pP][xX]$'))
end

-- The scanner accepts images only in actual tags, outside comments and
-- other tags' attribute values.
local function html_links(text, links, spans)
  local at = 1
  while true do
    local s = text:find('<', at, true)
    if not s then break end
    at = s + 1
    if in_code_span(spans, s) or docindex.escaped(text, s) then goto continue_tag end
    if text:sub(s, s + 3) == '<!--' then
      local _, e = text:find('-->', s + 4, true)
      at = (e or #text) + 1
      spans[#spans + 1] = { s, at - 1 }
    else
      local name, attrs_at = text:match('^</?([%a][%w-]*)()', s)
      if name and text:sub(attrs_at, attrs_at):match('[%s/>]') then
        local attrs, e = html_tag(text, attrs_at)
        if e then
          at = e + 1
          local src = attrs.src and vim.trim(decode_entities(attrs.src))
          if name:lower() == 'img' and text:sub(s + 1, s + 1) ~= '/' and src and src ~= '' then
            local width, height = css_pixels(attrs.width), css_pixels(attrs.height)
            if width ~= 0 and height ~= 0 then
              local meta = { html = true, want_width = width, want_height = height }
              links[#links + 1] = { s, e, src, nil, meta }
            end
          end
          spans[#spans + 1] = { s + 1, e }
        end
      end
    end
    ::continue_tag::
  end
end

-- `<img>` links of a whole block, whose lines are joined with newlines.
function M.img_tags(text, inline)
  local links = {}
  html_links(text, links, inline and code_spans(text) or {})
  return links
end

-- Whether the last `<img` of a line does not close on it.
function M.open_img_tag(line)
  if not line:find('<', 1, true) then return false end
  local after = line:match('.*<[iI][mM][gG]()%f[%s/>%z]')
  return after ~= nil and html_tag(line, after) == nil
end

-- Protect link destinations and titles, while allowing images in link text.
local function link_destinations(text, spans)
  local at = 1
  while true do
    local s = text:find('[', at, true)
    if not s then break end
    at = s + 1
    if not in_code_span(spans, s) and not docindex.escaped(text, s) then
      local close = docindex.bracket_end(text, s)
      if close and text:sub(close + 1, close + 1) == '(' then
        local _, e = inline_destination(text, close + 2)
        if e then spans[#spans + 1] = { close + 1, e } end
      end
    end
  end
end

-- Image links outside inline code, as { s, e, raw, ref, meta } (1-based bytes;
-- `ref` is the label of a reference image; `meta` only for wiki and HTML ones:
-- { wiki|html = true, want_width?, want_height? }), in text order.
-- `![alt](path "title")` always counts. `![alt][ref]`, `![ref][]` and `![ref]`
-- count only when `defs` (label -> destination, or a function returning it)
-- defines the label.
local function find_image_links(text, defs, protected, continuation)
  local links = {}
  if not has_image_candidate(text) then return links end
  local spans = code_spans(text)
  for _, span in ipairs(protected or {}) do spans[#spans + 1] = span end
  html_links(text, links, spans)
  if continuation and continuation.src then
    links[#links + 1] = { continuation.col + 1, #text, continuation.src, nil, continuation.meta, continuation }
  end
  if text:find('![', 1, true) then
    if text:find('](', 1, true) then link_destinations(text, spans) end
    if text:find('![[', 1, true) then wiki_links(text, links) end
  end
  local search_at = 1
  while search_at <= #text do
    local s = text:find('![', search_at, true)
    if not s then break end
    search_at = s + 2
    if in_code_span(spans, s) or docindex.escaped(text, s) then goto continue_image end
    local bracket_end = docindex.bracket_end(text, s + 1)
    if not bracket_end then goto continue_image end
    local alt = text:sub(s + 2, bracket_end - 1)
    local e, raw, ref, multiline
    local following = text:sub(bracket_end + 1, bracket_end + 1)
    if text:sub(s + 2, s + 2) == '[' then
      e = nil -- a `![[…]]` embed, handled by wiki_links
    elseif following == '(' then
      local dest, close = inline_destination(text, bracket_end + 2)
      if dest then e, raw = close, dest end
    elseif defs then
      if following == '[' then
        local label_end = docindex.bracket_end(text, bracket_end + 1)
        if label_end then
          local label = text:sub(bracket_end + 2, label_end - 1)
          ref, e = label ~= '' and label or alt, label_end
        elseif continuation and continuation.col == s - 1 then
          ref, e, multiline = continuation.label, #text, continuation
        end
      else
        ref, e = alt, bracket_end
      end
      if ref then
        if type(defs) == 'function' then defs = defs() or {} end
        raw = defs[docindex.normalize_label(ref)]
        if not raw then e, ref = nil, nil end
      end
    end
    if e then
      links[#links + 1] = { s, e, raw, ref, nil, multiline }
      search_at = e + 1
    end
    ::continue_image::
  end
  if #links == 0 then return links end

  -- Text order; a link inside an earlier one (an <img> in an alt text) or in
  -- inline code is dropped. A link inside inline code is literal text.
  table.sort(links, function(a, b) return a[1] < b[1] end)
  local kept, last_end = {}, 0
  for _, link in ipairs(links) do
    if link[1] > last_end and not docindex.escaped(text, link[1]) and not in_code_span(spans, link[1]) then
      kept[#kept + 1] = link
      last_end = link[2]
    end
  end
  return kept
end

M.find_image_links = find_image_links

-- Reference definitions of `buf`, as a lazy getter for find_image_links.
function M.buf_defs(buf)
  return function()
    local ok, index = pcall(docindex.get, buf)
    return ok and index.defs or nil
  end
end

function M.scan_markdown_image_text(deps, buf, row0, text, result, opts)
  if type(text) ~= 'string' or text == '' then return end
  opts = opts or {}
  local base_col = math.max(0, tonumber(opts.base_col) or 0)
  local virtual = opts.virtual == true
  for _, link in ipairs(find_image_links(text, M.buf_defs(buf), opts.protected, opts.continuation)) do
    local s, e, raw, meta = link[1], link[2], link[3], link[5]
    local path, failure
    if meta and meta.wiki then
      path, failure = M.resolve_wiki_image(buf, raw)
      if failure == 'pending' then path = nil end
    else
      path = M.resolve_image_path(buf, raw)
    end
    if path then
      local prefix = text:sub(1, s - 1)
      local prefix_width = vim.fn.strdisplaywidth(prefix)
      local match_width = vim.fn.strdisplaywidth(text:sub(s, e))
      local col0 = base_col + prefix_width
      local extra = nil
      if virtual then
        extra = {
          virtual = true,
          virtual_mark_col = base_col,
          virtual_prefix_width = prefix_width,
          virt_text_pos = opts.virt_text_pos,
          virt_text_win_col = opts.virt_text_win_col,
          source_span_height = opts.source_span_height,
        }
      else
        extra = {
          byte_col = s - 1,
          byte_end_col = e,
          continuation = link[6],
          source_span_height = link[6] and link[6].span,
        }
      end
      if link[4] then extra.ref_label = link[4] end
      if meta then
        extra.want_width, extra.want_height = meta.want_width, meta.want_height
      end
      add_markdown_image_link(deps, row0, col0, col0 + math.max(1, match_width), raw, result, extra, path,
        failure ~= 'pending' and failure or nil)
    end
  end
end

-- Image links of buffer line `row`, including one that continues on later lines.
function M.row_image_links(buf, row, text)
  if not has_image_candidate(text) then return {} end
  -- Index the document only for a link that is open at the end of the line.
  local index = (M.open_img_tag(text) or text:find('%]%[[^%]]*$')) and docindex.get(buf)
  return find_image_links(text, M.buf_defs(buf), index and index.protected[row], index and index.continuations[row])
end

-- `buf` lets `![ref]` forms count when the document defines the label.
function M.line_has_image_link(text, buf)
  return type(text) == 'string' and has_image_candidate(text)
    and #find_image_links(text, buf and M.buf_defs(buf)) > 0
end

function M.virt_text_to_plain(virt_text)
  if type(virt_text) ~= 'table' then return '' end
  local parts = {}
  for _, chunk in ipairs(virt_text) do
    local text = type(chunk) == 'table' and chunk[1] or nil
    if type(text) == 'string' then parts[#parts + 1] = text end
  end
  return table.concat(parts)
end

function M.virt_lines_to_plain(virt_lines)
  if type(virt_lines) ~= 'table' then return {} end
  local lines = {}
  for _, row in ipairs(virt_lines) do
    local parts = {}
    if type(row) == 'table' then
      for _, chunk in ipairs(row) do
        local text = type(chunk) == 'table' and chunk[1] or nil
        if type(text) == 'string' then parts[#parts + 1] = text end
      end
    end
    lines[#lines + 1] = table.concat(parts)
  end
  return lines
end

function M.collect_markdown_images(deps, buf, start_row, end_row)
  local result = {}
  local name = vim.api.nvim_buf_get_name(buf)
  local ext = vim.fn.fnamemodify(name, ':e'):lower()
  local filetype = vim.bo[buf].filetype
  if filetype ~= 'markdown' and filetype ~= 'markdown.mdx' and ext ~= 'md' and ext ~= 'markdown' then return result end
  if start_row >= end_row then return result end

  local ok, lines = pcall(vim.api.nvim_buf_get_lines, buf, start_row, end_row, false)
  if not ok then return result end

  local table_state = require('nvim_config.rendermark.table_state')
  -- Only parse table bounds when there is an image candidate to suppress.
  local table_rows
  local function in_table(row)
    table_rows = table_rows or table_state.table_source_rows(buf, start_row, end_row)
    return table_rows[row]
  end
  for i, line in ipairs(lines) do
    local row0 = start_row + i - 1
    local table_images = table_state.table_row(buf, row0)
    if table_images then
      for _, image in ipairs(table_images) do result[#result + 1] = vim.deepcopy(image) end
    elseif has_image_candidate(line) and not in_table(row0) then
      local index = docindex.get(buf)
      if not docindex.in_fence(index, row0) then
        M.scan_markdown_image_text(deps, buf, row0, line, result, {
          protected = index.protected[row0],
          continuation = index.continuations[row0],
        })
      end
    end
  end

  local ok_marks, marks = pcall(vim.api.nvim_buf_get_extmarks, buf, -1, { start_row, 0 }, { end_row, 0 }, { details = true })
  if ok_marks then
    local owned = require('nvim_config.rendermark.image.extmarks').owned_namespaces()
    local views = require('nvim_config.rendermark.view')
    for _, mark in ipairs(marks) do
      local row0 = mark[2]
      local col0 = mark[3]
      local details = mark[4] or {}
      -- Visual wrap renders the source already scanned above. Its code spans
      -- may have lost their backticks, so they cannot be parsed as Markdown again.
      if views.owned(details.ns_id) then goto continue_mark end
      if table_state.table_row(buf, row0) then goto continue_mark end
      if row0 and not owned[details.ns_id] and details.ns_id ~= deps.image_ns() and details.virt_text ~= nil then
        local text = M.virt_text_to_plain(details.virt_text)
        if M.line_has_image_link(text) and not in_table(row0) then
          M.scan_markdown_image_text(deps, buf, row0, text, result, {
            base_col = col0,
            virtual = true,
            virt_text_pos = details.virt_text_pos,
            virt_text_win_col = details.virt_text_win_col,
            source_span_height = deps.diagram_block_span(buf, row0),
          })
        end
      end
      if row0 and not owned[details.ns_id] and details.ns_id ~= deps.image_ns() and details.virt_lines ~= nil then
        local lines = M.virt_lines_to_plain(details.virt_lines)
        for idx, text in ipairs(lines) do
          if has_image_candidate(text) and not in_table(row0) then
            M.scan_markdown_image_text(deps, buf, row0 + idx - 1, text, result, {
              base_col = 0,
              virtual = true,
            })
          end
        end
      end
      ::continue_mark::
    end
  end

  return result
end

return M
