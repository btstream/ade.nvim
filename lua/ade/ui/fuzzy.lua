-- Pure LuaJIT port of fzf's `algo.go` fuzzy scorer & extended query parser,
-- inspired by `snacks.nvim`'s zero-flicker matcher (`score.lua` + `matcher.lua`).
--
-- Single-pass synchronous scoring (<0.3 ms for hundreds of items), zero
-- external subprocesses, zero double-render flicker, case-insensitive by
-- default, UTF-8 safe (including CJK), and identical match spans for both
-- ranking and highlighting.
local M = {}

-- Exact scoring constants from junegunn/fzf `src/algo/algo.go`.
local SCORE_MATCH = 16
local SCORE_GAP_START = -3
local SCORE_GAP_EXTENSION = -1

local BONUS_BOUNDARY = 8 -- SCORE_MATCH / 2
local BONUS_NONWORD = 8
local BONUS_BOUNDARY_WHITE = 10 -- BONUS_BOUNDARY + 2
local BONUS_BOUNDARY_DELIMITER = 9 -- BONUS_BOUNDARY + 1
local BONUS_CAMEL_123 = 7 -- BONUS_BOUNDARY - 1
local BONUS_CONSECUTIVE = 4 -- -(SCORE_GAP_START + SCORE_GAP_EXTENSION)
local BONUS_FIRST_CHAR_MULTIPLIER = 2
local BONUS_NO_PATH_SEP = 6 -- BONUS_BOUNDARY - 2 (filename/leaf bonus)

local CHAR_WHITE = 0
local CHAR_NONWORD = 1
local CHAR_DELIMITER = 2
local CHAR_LOWER = 3
local CHAR_UPPER = 4
local CHAR_NUMBER = 5

local CHAR_CLASS = {}
for b = 0, 255 do
  local c = CHAR_NONWORD
  local ch = string.char(b)
  if ch:match("%s") then
    c = CHAR_WHITE
  elseif ch:match("[/\\,:;|]") then
    c = CHAR_DELIMITER
  elseif b >= 48 and b <= 57 then
    c = CHAR_NUMBER
  elseif b >= 65 and b <= 90 then
    c = CHAR_UPPER
  elseif b >= 97 and b <= 122 then
    c = CHAR_LOWER
  elseif b >= 128 then
    -- Treat UTF-8 multibyte bytes as word letters so CJK/accented text gets
    -- clean boundary bonuses after spaces/delimiters.
    c = CHAR_LOWER
  end
  CHAR_CLASS[b] = c
end

local BONUS_MATRIX = {}
for prev = 0, 5 do
  BONUS_MATRIX[prev] = {}
  for curr = 0, 5 do
    local bonus = 0
    if curr > CHAR_NONWORD then
      if prev == CHAR_WHITE then
        bonus = BONUS_BOUNDARY_WHITE
      elseif prev == CHAR_DELIMITER then
        bonus = BONUS_BOUNDARY_DELIMITER
      elseif prev == CHAR_NONWORD then
        bonus = BONUS_BOUNDARY
      end
    end
    if (prev == CHAR_LOWER and curr == CHAR_UPPER) or (prev ~= CHAR_NUMBER and curr == CHAR_NUMBER) then
      bonus = BONUS_CAMEL_123
    end
    if bonus == 0 then
      if curr == CHAR_NONWORD or curr == CHAR_DELIMITER then
        bonus = BONUS_NONWORD
      elseif curr == CHAR_WHITE then
        bonus = BONUS_BOUNDARY_WHITE
      end
    end
    BONUS_MATRIX[prev][curr] = bonus
  end
end

---@param str string
---@param pos integer 1-based byte index
---@return boolean
local function is_left_boundary(str, pos)
  return pos <= 1 or CHAR_CLASS[str:byte(pos - 1)] < CHAR_LOWER
end

---@param str string
---@param pos integer 1-based inclusive end byte index
---@return boolean
local function is_right_boundary(str, pos)
  return pos >= #str or CHAR_CLASS[str:byte(pos + 1)] < CHAR_LOWER
end

---Split a UTF-8 string into its character byte slices without crossing into
---Vimscript (`vim.fn.split`).
---@param s string
---@return string[]
local function utf8_chars(s)
  local out = {}
  local i, n = 1, #s
  while i <= n do
    local b = s:byte(i)
    local len
    if b < 0x80 then
      len = 1
    elseif b < 0xE0 then
      len = 2
    elseif b < 0xF0 then
      len = 3
    else
      len = 4
    end
    out[#out + 1] = s:sub(i, math.min(n, i + len - 1))
    i = i + len
  end
  return out
end

---Merge overlapping or adjacent 0-based half-open byte ranges `[s, e)`.
---@param ranges {s: integer, e: integer}[]
---@return {s: integer, e: integer}[]
local function merge_ranges(ranges)
  if #ranges <= 1 then
    return ranges
  end
  table.sort(ranges, function(a, b)
    if a.s == b.s then
      return a.e < b.e
    end
    return a.s < b.s
  end)
  local out = { { s = ranges[1].s, e = ranges[1].e } }
  for i = 2, #ranges do
    local cur = ranges[i]
    local last = out[#out]
    if cur.s <= last.e then
      if cur.e > last.e then
        last.e = cur.e
      end
    else
      out[#out + 1] = { s = cur.s, e = cur.e }
    end
  end
  return out
end

---Score a list of matched 1-based byte intervals `{ {s, e}, ... }` against
---`str_orig` using fzf's `algo.go` formula.
---@param str_orig string
---@param spans { [1]: integer, [2]: integer }[]
---@param is_path boolean|nil
---@return integer
local function score_spans(str_orig, spans, is_path)
  local total = 0
  local consecutive = 0
  local first_bonus = 0
  local prev_end = nil
  local first_start = spans[1][1]
  local prev_class = first_start > 1 and (CHAR_CLASS[str_orig:byte(first_start - 1)] or CHAR_NONWORD) or CHAR_WHITE

  if is_path and not str_orig:find("/", first_start + 1, true) and not str_orig:find("\\", first_start + 1, true) then
    total = total + BONUS_NO_PATH_SEP
  end

  for idx = 1, #spans do
    local s = spans[idx][1]
    local e = spans[idx][2]
    local class = CHAR_CLASS[str_orig:byte(s)] or CHAR_NONWORD
    local gap = prev_end and (s - prev_end - 1) or 0
    local bonus
    if gap > 0 then
      prev_class = CHAR_CLASS[str_orig:byte(s - 1)] or CHAR_NONWORD
      bonus = BONUS_MATRIX[prev_class][class] or 0
      total = total + SCORE_GAP_START + (gap - 1) * SCORE_GAP_EXTENSION
      consecutive = 0
      first_bonus = 0
    else
      bonus = BONUS_MATRIX[prev_class][class] or 0
      if consecutive == 0 then
        first_bonus = bonus
      else
        if bonus >= BONUS_BOUNDARY and bonus > first_bonus then
          first_bonus = bonus
        end
        bonus = math.max(bonus, first_bonus, BONUS_CONSECUTIVE)
      end
      consecutive = consecutive + 1
    end
    if not prev_end then
      bonus = bonus * BONUS_FIRST_CHAR_MULTIPLIER
    end
    total = total + SCORE_MATCH + bonus
    prev_class = CHAR_CLASS[str_orig:byte(e)] or CHAR_NONWORD
    prev_end = e
  end

  -- Tie-break gently toward shorter strings (matches fzf preference).
  return total * 100 - #str_orig
end

---Score a contiguous 1-based byte slice `[from, to]` against `str_orig`.
---@param str_orig string
---@param from integer
---@param to integer
---@param is_path boolean|nil
---@return integer
local function score_slice(str_orig, from, to, is_path)
  local spans = {}
  local i = from
  while i <= to do
    local b = str_orig:byte(i)
    local len = b < 0x80 and 1 or (b < 0xE0 and 2 or (b < 0xF0 and 3 or 4))
    local e = math.min(to, i + len - 1)
    spans[#spans + 1] = { i, e }
    i = e + 1
  end
  return score_spans(str_orig, spans, is_path)
end

---Forward-scan then backward-tighten fuzzy match from every occurrence of
---`chars[1]`, returning the highest-scoring fzf `algo.go` match and its
---0-based half-open byte ranges.
---@param str_lower string
---@param str_orig string
---@param chars string[]
---@param is_path boolean|nil
---@return integer|nil score, {s: integer, e: integer}[]|nil ranges
local function fuzzy_match(str_lower, str_orig, chars, is_path)
  local n = #chars
  if n == 0 then
    return 0, {}
  end

  local best_score = nil
  local best_spans = nil
  local init = 1
  local first_char = chars[1]

  while true do
    local s1, e1 = str_lower:find(first_char, init, true)
    if not s1 then
      break
    end

    -- Forward scan to verify a subsequence exists starting at `s1`.
    local spans = { { s1, e1 } }
    local pos = e1 + 1
    local ok = true
    for i = 2, n do
      local fs, fe = str_lower:find(chars[i], pos, true)
      if not fs then
        ok = false
        break
      end
      spans[i] = { fs, fe }
      pos = fe + 1
    end
    if not ok then
      break
    end

    -- Backward tighten (fzf FuzzyMatchV1): pull earlier characters rightward
    -- toward the end of the match so consecutive runs snap together tightly.
    if n > 1 then
      local limit = spans[n][1] - 1
      for i = n - 1, 1, -1 do
        local ch = chars[i]
        local search_from = spans[i][1]
        local last_s, last_e = spans[i][1], spans[i][2]
        while true do
          local ns, ne = str_lower:find(ch, search_from + 1, true)
          if not ns or ne > limit then
            break
          end
          last_s, last_e = ns, ne
          search_from = ns
        end
        spans[i] = { last_s, last_e }
        limit = last_s - 1
      end
    end

    local sc = score_spans(str_orig, spans, is_path)
    if best_score == nil or sc > best_score then
      best_score = sc
      best_spans = spans
    end

    -- Advance past the earliest matched position so we inspect later windows
    -- (e.g. skip `open[c]ode` and discover contiguous `Changhe`).
    init = math.max(s1, spans[1][1]) + 1
  end

  if not best_score or not best_spans then
    return nil, nil
  end
  local ranges = {}
  for i = 1, #best_spans do
    ranges[i] = { s = best_spans[i][1] - 1, e = best_spans[i][2] }
  end
  return best_score, merge_ranges(ranges)
end

---Parse a single fzf-style extended search token.
---@param raw string
---@return table|nil
local function parse_token(raw)
  local negate = false
  local s = raw
  if s:sub(1, 1) == "!" then
    negate = true
    s = s:sub(2)
  end
  if s == "" then
    return nil
  end
  local kind = "fuzzy"
  if s:sub(1, 1) == "'" then
    s = s:sub(2)
    if #s >= 2 and s:sub(-1) == "'" then
      kind = "word"
      s = s:sub(1, -2)
    else
      kind = "exact"
    end
  else
    local prefix = s:sub(1, 1) == "^"
    local suffix = s:sub(-1) == "$"
    if prefix and suffix then
      kind = "equal"
      s = s:sub(2, -2)
    elseif prefix then
      kind = "prefix"
      s = s:sub(2)
    elseif suffix then
      kind = "suffix"
      s = s:sub(1, -2)
    end
  end
  if s == "" then
    return nil
  end
  local low = s:lower()
  return {
    kind = kind,
    negate = negate,
    value = s,
    lower = low,
    chars = kind == "fuzzy" and utf8_chars(low) or nil,
  }
end

---Parse a query into AND-joined clauses, where each clause is a list of
---OR-joined tokens (split by standalone `|`).
---@param query string|nil
---@return table[][] clauses
function M.parse_query(query)
  if type(query) ~= "string" then
    return {}
  end
  local raw_words = {}
  for word in query:gmatch("%S+") do
    raw_words[#raw_words + 1] = word
  end
  if #raw_words == 0 then
    return {}
  end
  local clauses = {}
  local i = 1
  while i <= #raw_words do
    if raw_words[i] == "|" then
      i = i + 1
    else
      local group = {}
      local tok = parse_token(raw_words[i])
      if tok then
        group[#group + 1] = tok
      end
      while raw_words[i + 1] == "|" and raw_words[i + 2] ~= nil do
        local alt = parse_token(raw_words[i + 2])
        if alt then
          group[#group + 1] = alt
        end
        i = i + 2
      end
      if #group > 0 then
        clauses[#clauses + 1] = group
      end
      i = i + 1
    end
  end
  return clauses
end

---Match one parsed token (ignoring `token.negate`) against `text` using fzf's
---case-insensitive scoring rules.
---@param token table
---@param str_lower string
---@param str_orig string
---@param is_path boolean|nil
---@return boolean matched, integer score, {s: integer, e: integer}[] ranges
local function match_positive(token, str_lower, str_orig, is_path)
  local low = token.lower
  local kind = token.kind

  if kind == "equal" then
    if str_lower == low then
      return true, score_slice(str_orig, 1, #str_orig, is_path) + 20000, { { s = 0, e = #str_orig } }
    end
    return false, 0, {}
  end

  if kind == "prefix" then
    if str_lower:sub(1, #low) == low then
      return true, score_slice(str_orig, 1, #low, is_path) + 10000, { { s = 0, e = #low } }
    end
    return false, 0, {}
  end

  if kind == "suffix" then
    if #str_lower >= #low and str_lower:sub(-#low) == low then
      local from = #str_orig - #low + 1
      return true, score_slice(str_orig, from, #str_orig, is_path) + 8000, { { s = from - 1, e = #str_orig } }
    end
    return false, 0, {}
  end

  if kind == "exact" or kind == "word" then
    local best_score, best_from, best_to = nil, nil, nil
    local from, to = str_lower:find(low, 1, true)
    while from and to do
      local valid = kind == "exact" or (is_left_boundary(str_orig, from) and is_right_boundary(str_orig, to))
      if valid then
        local sc = score_slice(str_orig, from, to, is_path) + 4000
        if best_score == nil or sc > best_score then
          best_score, best_from, best_to = sc, from, to
        end
      end
      from, to = str_lower:find(low, from + 1, true)
    end
    if best_score then
      return true, best_score, { { s = best_from - 1, e = best_to } }
    end
    return false, 0, {}
  end

  local sc, ranges = fuzzy_match(str_lower, str_orig, token.chars, is_path)
  if sc ~= nil then
    return true, sc, ranges or {}
  end
  return false, 0, {}
end

---@param clauses table[][]
---@param text string
---@param is_path boolean|nil
---@return integer|nil score, {s: integer, e: integer}[]|nil ranges
local function score_clauses(clauses, text, is_path)
  if #clauses == 0 then
    return 0, {}
  end
  local str_lower = text:lower()
  local total_score = 0
  local all_ranges = {}
  for _, group in ipairs(clauses) do
    local best_score = nil
    local best_ranges = nil
    for _, tok in ipairs(group) do
      local hit, sc, ranges = match_positive(tok, str_lower, text, is_path)
      if tok.negate then
        if not hit and best_score == nil then
          best_score = 0
          best_ranges = {}
        end
      elseif hit then
        if best_score == nil or sc > best_score then
          best_score = sc
          best_ranges = ranges
        end
      end
    end
    if best_score == nil then
      return nil, nil
    end
    total_score = total_score + best_score
    for _, r in ipairs(best_ranges or {}) do
      all_ranges[#all_ranges + 1] = r
    end
  end
  return total_score, merge_ranges(all_ranges)
end

---Score `query` against `text` (case-insensitive fzf `algo.go` scorer).
---Returns `nil` when `text` does not satisfy all clauses.
---@param query string|nil
---@param text string|nil
---@param opts { is_path?: boolean }|nil
---@return integer|nil score, {s: integer, e: integer}[]|nil ranges
function M.score(query, text, opts)
  local clauses = M.parse_query(query)
  return score_clauses(clauses, tostring(text or ""), opts and opts.is_path)
end

---Return merged 0-based half-open byte ranges when `query` matches `text`, or
---`nil` on miss. Drop-in replacement for `picker.fuzzy_ranges`.
---@param query string|nil
---@param text string|nil
---@param opts { is_path?: boolean }|nil
---@return {s: integer, e: integer}[]|nil
function M.ranges(query, text, opts)
  local sc, ranges = M.score(query, text, opts)
  if sc == nil then
    return nil
  end
  return ranges
end

---Return highlight byte ranges for all positive tokens in `query` that appear
---in `text` (useful when a row matched on a hidden field like `model.id` and
---only some tokens appear in the displayed row).
---@param query string|nil
---@param text string|nil
---@param opts { is_path?: boolean }|nil
---@return {s: integer, e: integer}[]
function M.highlight_ranges(query, text, opts)
  text = tostring(text or "")
  local clauses = M.parse_query(query)
  if #clauses == 0 then
    return {}
  end
  local str_lower = text:lower()
  local is_path = opts and opts.is_path
  local all_ranges = {}
  for _, group in ipairs(clauses) do
    local best_score = nil
    local best_ranges = nil
    for _, tok in ipairs(group) do
      if not tok.negate then
        local hit, sc, ranges = match_positive(tok, str_lower, text, is_path)
        if hit and (best_score == nil or sc > best_score) then
          best_score = sc
          best_ranges = ranges
        end
      end
    end
    for _, r in ipairs(best_ranges or {}) do
      all_ranges[#all_ranges + 1] = r
    end
  end
  return merge_ranges(all_ranges)
end

---Filter and rank `items` in a single synchronous pass using fzf's `algo.go`
---scoring rules. Equal-score ties preserve the original input order.
---@generic T
---@param items T[]
---@param query string|nil
---@param key_or_opts (fun(item: T): string)|{ key: fun(item: T): string, is_path?: boolean, scheme?: string }
---@return T[]
function M.filter(items, query, key_or_opts)
  items = items or {}
  local key_fn = type(key_or_opts) == "function" and key_or_opts or (key_or_opts and key_or_opts.key)
  local is_path = type(key_or_opts) == "table" and (key_or_opts.is_path == true or key_or_opts.scheme == "path")
  local clauses = M.parse_query(query)
  if #clauses == 0 then
    local copy = {}
    for i, item in ipairs(items) do
      copy[i] = item
    end
    return copy
  end
  local scored = {}
  for idx, item in ipairs(items) do
    local sc = score_clauses(clauses, tostring(key_fn(item) or ""), is_path)
    if sc ~= nil then
      scored[#scored + 1] = { item = item, score = sc, idx = idx }
    end
  end
  table.sort(scored, function(a, b)
    if a.score ~= b.score then
      return a.score > b.score
    end
    return a.idx < b.idx
  end)
  local out = {}
  for i, entry in ipairs(scored) do
    out[i] = entry.item
  end
  return out
end

---Create a tiny incremental filter cache (like `snacks.nvim`'s `subset`
---pruning): extending a pure word query (e.g. `chan` -> `chang` -> `changhe`)
---only re-scores the previous hit set instead of scanning every item.
---@return table
function M.new_cache()
  return {
    query = nil,
    source = nil,
    source_len = 0,
    results = nil,
  }
end

---Filter `items` through an incremental cache created by `M.new_cache()`.
---@generic T
---@param cache table
---@param items T[]
---@param query string|nil
---@param key_or_opts (fun(item: T): string)|{ key: fun(item: T): string, is_path?: boolean, scheme?: string }
---@return T[]
function M.filter_cached(cache, items, query, key_or_opts)
  local q = vim.trim(tostring(query or ""))
  if cache.source == items and cache.source_len == #items and cache.query == q and cache.results ~= nil then
    return cache.results
  end
  local pool = items
  if
    cache.source == items
    and cache.source_len == #items
    and type(cache.query) == "string"
    and cache.query ~= ""
    and cache.results ~= nil
    and q:sub(1, #cache.query) == cache.query
    and not q:find("[^%s%w]")
    and not cache.query:find("[^%s%w]")
  then
    pool = cache.results
  end
  local ranked = M.filter(pool, q, key_or_opts)
  cache.source = items
  cache.source_len = #items
  cache.query = q
  cache.results = ranked
  return ranked
end

M.filter_builtin = M.filter

return M
