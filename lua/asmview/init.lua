local ccdb = require("asmview.ccdb")

local M = {}

local is_x86 = vim.uv.os_uname().machine:match("x86_64") ~= nil
local ns = vim.api.nvim_create_namespace("asmview")
local src_hl_ns = vim.api.nvim_create_namespace("asmview_source_hl")
local asm_hl_ns = vim.api.nvim_create_namespace("asmview_asm_hl")
local range_ns = vim.api.nvim_create_namespace("asmview_range")
local live_group = vim.api.nvim_create_augroup("asmview_live", { clear = true })

local function set_hl_defaults()
  vim.api.nvim_set_hl(0, "AsmViewSource", { default = true, link = "Visual" })
  vim.api.nvim_set_hl(0, "AsmViewAsm", { default = true, link = "Visual" })
end
set_hl_defaults()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("asmview_hl", { clear = true }),
  callback = set_hl_defaults,
})

M.config = {
  opt_level = "2",
  intel = true, -- Intel syntax (x86 host compiler only)
  live = true, -- recompile when the source buffer is written
  -- Highlight the matching lines in the other window as the cursor moves:
  -- "both", "asm_to_source" (cursor in asm), "source_to_asm" (cursor in source) or "off"
  sync_cursor = "both",
  window = {
    float = false, -- true: floating window over the source window instead of a split
    -- Float size as a fraction of the source window (0-1] or an absolute number of cells.
    -- The float is anchored to the right edge of the source window.
    width = 0.5,
    height = 1,
    border = nil, -- nil = 'winborder' (Neovim 0.11+), else any nvim_open_win border
  },
  ccdb = {
    enabled = true,
    search_dirs = { ".", "build", "out", "cmake-build-debug", "cmake-build-release" },
    opt_level = nil, -- nil = keep the project's own -O flags
  },
  stack = {
    enabled = true,
    warn = 256, -- bytes
    error = 1024, -- bytes
  },
  compilers = {
    c = function(src, out, o)
      local cmd = { "gcc", "-S", "-g", "-O" .. o.opt, "-fno-asynchronous-unwind-tables", "-I", o.dir }
      if o.intel then table.insert(cmd, "-masm=intel") end
      vim.list_extend(cmd, { src, "-o", out })
      return cmd
    end,
    cpp = function(src, out, o)
      local cmd = { "g++", "-S", "-g", "-O" .. o.opt, "-fno-asynchronous-unwind-tables", "-I", o.dir }
      if o.intel then table.insert(cmd, "-masm=intel") end
      vim.list_extend(cmd, { src, "-o", out })
      return cmd
    end,
    rust = function(src, out, o)
      local cmd = { "rustc", "--crate-type=lib", "--emit=asm", "-g", "-C", "opt-level=" .. o.opt }
      if o.intel then vim.list_extend(cmd, { "-C", "llvm-args=-x86-asm-syntax=intel" }) end
      vim.list_extend(cmd, { "-o", out, src })
      return cmd
    end,
  },
  demangle = {
    cpp = { "c++filt" },
    rust = { "rustfilt" },
  },
}

local sync_modes = { both = true, asm_to_source = true, source_to_asm = true, off = true }

function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  local v = M.config.sync_cursor
  if v == true then v = "both" elseif v == false then v = "off" end
  if not sync_modes[v] then
    vim.notify(("asmview: invalid sync_cursor %s, using \"both\""):format(vim.inspect(v)), vim.log.levels.WARN)
    v = "both"
  end
  M.config.sync_cursor = v
end

-- Output window ------------------------------------------------------------

-- buf/win: the asm output. src_buf: the buffer it was generated from.
-- srcmap[row]: source line for that asm row, or false. range: extmark ids
-- in src_buf marking the selection, so it follows edits.
local state = { buf = nil, win = nil, src_buf = nil, srcmap = nil, range = nil }

local function clear_source_hl()
  if state.src_buf and vim.api.nvim_buf_is_valid(state.src_buf) then
    vim.api.nvim_buf_clear_namespace(state.src_buf, src_hl_ns, 0, -1)
  end
end

local function clear_asm_hl()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    vim.api.nvim_buf_clear_namespace(state.buf, asm_hl_ns, 0, -1)
  end
end

-- dir: "asm_to_source" or "source_to_asm"
local function sync_enabled(dir)
  local v = M.config.sync_cursor
  return v == "both" or v == dir
end

-- Scroll `win` so `line` is visible, if it is not already.
local function reveal(win, line)
  if line < vim.fn.line("w0", win) or line > vim.fn.line("w$", win) then
    vim.api.nvim_win_set_cursor(win, { line, 0 })
  end
end

-- Cursor in the asm window: highlight the source line behind that row.
local function sync_source()
  clear_source_hl()
  local src = state.src_buf
  if not (sync_enabled("asm_to_source") and state.srcmap and src and vim.api.nvim_buf_is_valid(src)) then
    return
  end
  local line = state.srcmap[vim.api.nvim_win_get_cursor(0)[1]]
  if not line or line > vim.api.nvim_buf_line_count(src) then return end

  vim.api.nvim_buf_set_extmark(src, src_hl_ns, line - 1, 0, { line_hl_group = "AsmViewSource" })
  local tab = vim.api.nvim_get_current_tabpage()
  for _, win in ipairs(vim.fn.win_findbuf(src)) do
    if vim.api.nvim_win_get_tabpage(win) == tab then
      reveal(win, line)
      break
    end
  end
end

-- Cursor in the source window: highlight every asm row generated from that line.
local function sync_asm()
  clear_asm_hl()
  local win, buf = state.win, state.buf
  if not (sync_enabled("source_to_asm") and state.srcmap and win and vim.api.nvim_win_is_valid(win)
      and vim.api.nvim_win_get_buf(win) == buf) then
    return
  end
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local first
  for row, l in ipairs(state.srcmap) do
    if l == line then
      first = first or row
      vim.api.nvim_buf_set_extmark(buf, asm_hl_ns, row - 1, 0, { line_hl_group = "AsmViewAsm" })
    end
  end
  if first then reveal(win, first) end
end

-- Floating window config: the right part of `src_win`, sized by
-- config.window.width/height (fractions of the source window, or cells).
local function float_config(src_win)
  local o = M.config.window
  local border = o.border
  if border == nil then
    border = vim.o.winborder ~= "" and vim.o.winborder or "none"
  end
  local pad = (border == "none" or border == "") and 0 or 2

  local W, H = vim.api.nvim_win_get_width(src_win), vim.api.nvim_win_get_height(src_win)
  local function size(v, total)
    local n = v <= 1 and math.floor(total * v) or math.floor(v)
    return math.max(1, math.min(n, total) - pad)
  end
  local w, h = size(o.width, W), size(o.height, H)
  return {
    relative = "win",
    win = src_win,
    row = 0,
    col = W - w - pad,
    width = w,
    height = h,
    border = border,
  }
end

local function is_float(win)
  return vim.api.nvim_win_get_config(win).relative ~= ""
end

-- Keep the float glued to its source window when windows are resized.
vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
  group = vim.api.nvim_create_augroup("asmview_float", { clear = true }),
  callback = function()
    local win = state.win
    if not (win and vim.api.nvim_win_is_valid(win) and is_float(win)) then return end
    local src_win = vim.api.nvim_win_get_config(win).win
    if src_win and vim.api.nvim_win_is_valid(src_win) then
      vim.api.nvim_win_set_config(win, float_config(src_win))
    else
      vim.api.nvim_win_close(win, true)
    end
  end,
})

-- A float whose source window closes would be left anchored to nothing.
vim.api.nvim_create_autocmd("WinClosed", {
  group = "asmview_float",
  callback = function(args)
    local win = state.win
    if not (win and vim.api.nvim_win_is_valid(win) and is_float(win)) then return end
    if vim.api.nvim_win_get_config(win).win == tonumber(args.match) then
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(win) then vim.api.nvim_win_close(win, true) end
      end)
    end
  end,
})

local function open_window(src_win, focus)
  local float = M.config.window.float
  local win = state.win
  if win and vim.api.nvim_win_is_valid(win) and is_float(win) ~= float then
    vim.api.nvim_win_close(win, true) -- the window style changed in config
    win = nil
  end

  if not (win and vim.api.nvim_win_is_valid(win)) then
    if float then
      win = vim.api.nvim_open_win(state.buf, focus, float_config(src_win))
    else
      win = vim.api.nvim_open_win(state.buf, false, { split = "right", win = src_win })
    end
    state.win = win
  else
    vim.api.nvim_win_set_buf(win, state.buf)
    if float then
      vim.api.nvim_win_set_config(win, float_config(src_win))
      if focus then vim.api.nvim_set_current_win(win) end
    end
  end
end

local function show_output(lines, marks, srcmap, src_win, focus)
  if not (state.buf and vim.api.nvim_buf_is_valid(state.buf)) then
    state.buf = vim.api.nvim_create_buf(false, true)
    vim.bo[state.buf].filetype = "asm"
    vim.bo[state.buf].bufhidden = "hide"
    vim.api.nvim_create_autocmd("CursorMoved", { buffer = state.buf, callback = sync_source })
    vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, { buffer = state.buf, callback = clear_source_hl })
    vim.keymap.set("n", "q", "<cmd>close<CR>", { buffer = state.buf, nowait = true, desc = "Close asmview" })
  end
  state.srcmap = srcmap
  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
  for _, m in ipairs(marks or {}) do
    pcall(vim.api.nvim_buf_set_extmark, state.buf, ns, m.row - 1, 0, {
      virt_text = { { m.text, m.hl } },
      virt_text_pos = "eol",
    })
  end

  if not vim.api.nvim_win_is_valid(src_win) then src_win = vim.api.nvim_get_current_win() end
  open_window(src_win, focus)
  local cur = vim.api.nvim_get_current_buf()
  if cur == state.buf then
    sync_source()
  elseif cur == state.src_buf then
    sync_asm()
  end
end

-- Assembly filtering -------------------------------------------------------

-- Keep only instructions whose .loc points at lines l1..l2 of our source.
-- Also returns the function labels that were emitted (with their row) and
-- every function that contributed code to the selection, and a map from
-- output row to source line (false for labels).
local function filter(asm, src_name, l1, l2, src_lines)
  local files, out, pending, map = {}, {}, {}, {}
  local labels, used, seen = {}, {}, {}
  local cur, last, func

  for _, line in ipairs(asm) do
    local fnum, rest = line:match("^%s*%.file%s+(%d+)%s+(.*)$")
    local lf, ll = line:match("^%s*%.loc%s+(%d+)%s+(%d+)")
    local label = line:match("^([%w_.$@]+):") or line:match('^"([^"]+)":') -- GCC 16+ quotes symbols

    if fnum then
      if rest:find(src_name, 1, true) then files[fnum] = true end
    elseif lf then
      cur = files[lf] and tonumber(ll) or nil
      if func and not func.first_loc and cur and cur > 0 then func.first_loc = cur end
    elseif label then
      local is_func = not label:match("^%.")
      if is_func then func = { name = label } end
      table.insert(pending, { text = line, func = is_func and func or nil })
    elseif line:match("^%s*%.") or line:match("^%s*[#;@]") or line:match("^%s*//")
        or not line:match("%S") then
      -- directive, comment or blank: skip
    elseif cur and cur >= l1 and cur <= l2 then
      for _, p in ipairs(pending) do
        table.insert(out, p.text)
        table.insert(map, false)
        if p.func then table.insert(labels, { row = #out, func = p.func }) end
      end
      pending = {}
      if func and not seen[func] then
        seen[func] = true
        table.insert(used, func)
      end
      if cur ~= last then
        table.insert(out, ("; %d: %s"):format(cur, vim.trim(src_lines[cur] or "")))
        table.insert(map, cur)
        last = cur
      end
      table.insert(out, line)
      table.insert(map, cur)
    else
      pending = {}
    end
  end
  return out, labels, used, map
end

-- Stack usage (.su files) ---------------------------------------------------

local function parse_su(lines, src_name)
  local su = { by_name = {}, by_line = {} }
  for _, l in ipairs(lines) do
    local file, ln, name, bytes, kind = l:match("^(.-):(%d+):%d+:(.-)\t(%d+)\t(.*)$")
    if file and file:find(src_name, 1, true) then
      local e = { line = tonumber(ln), name = name, bytes = tonumber(bytes), kind = vim.trim(kind) }
      su.by_name[name] = e
      table.insert(su.by_line, e)
    end
  end
  table.sort(su.by_line, function(a, b) return a.line < b.line end)
  return #su.by_line > 0 and su or nil
end

local function read_su(tmpdir, cwd, src_name)
  local files = vim.fn.glob(tmpdir .. "/*.su", false, true)
  -- Some GCC versions write the .su next to the input name in the cwd instead.
  local stray = vim.fs.joinpath(cwd or vim.fn.getcwd(), (src_name:gsub("%.[^.]+$", ".su")))
  local has_stray = vim.uv.fs_stat(stray) ~= nil
  if has_stray then table.insert(files, stray) end

  local lines = {}
  for _, f in ipairs(files) do
    vim.list_extend(lines, vim.fn.readfile(f))
  end
  if has_stray then os.remove(stray) end
  return parse_su(lines, src_name)
end

-- Match by name (C), else by the closest declaration at or above the
-- function's first source line (C++, where labels are mangled).
local function su_lookup(su, func)
  if su.by_name[func.name] then return su.by_name[func.name] end
  if not func.first_loc then return nil end
  local best
  for _, e in ipairs(su.by_line) do
    if e.line > func.first_loc then break end
    best = e
  end
  return best
end

local function su_text(e)
  if e.kind == "static" then return ("%d B"):format(e.bytes) end
  return ("%d B, %s"):format(e.bytes, e.kind)
end

local function su_hl(e)
  local cfg = M.config.stack
  local unbounded = e.kind:find("dynamic") and not e.kind:find("bounded")
  if unbounded or e.bytes >= cfg.error then return "DiagnosticError" end
  if e.bytes >= cfg.warn then return "DiagnosticWarn" end
  return "DiagnosticOk"
end

local function stack_header(su, used)
  local rows, seen, width = {}, {}, 0
  for _, f in ipairs(used) do
    local e = su_lookup(su, f)
    if e and not seen[e] then
      seen[e] = true
      table.insert(rows, e)
      width = math.max(width, #e.name)
    end
  end
  if #rows == 0 then return {} end

  local lines = { "; stack usage (own frame, excludes callees):" }
  for _, e in ipairs(rows) do
    table.insert(lines, (";   %-" .. width .. "s  %s"):format(e.name, su_text(e)))
  end
  table.insert(lines, "")
  return lines
end

-- Command resolution -------------------------------------------------------

local function resolve_command(buf, ft, src, out)
  local file = vim.api.nvim_buf_get_name(buf)
  local dir = vim.fs.dirname(file)
  local cmd, cwd, note

  if M.config.ccdb.enabled and (ft == "c" or ft == "cpp") and file ~= "" then
    local db = ccdb.find(dir, M.config.ccdb.search_dirs)
    if db then
      local entry, err, approx = ccdb.entry_for(db, file)
      if entry then
        cmd = ccdb.compile_args(entry, {
          opt = M.config.ccdb.opt_level, src = src, out = out, src_dir = dir,
        })
        cwd = entry.directory
        note = ("; %s, flags from %s"):format(vim.fs.basename(cmd[1]), vim.fn.fnamemodify(db, ":~"))
        if approx then note = note .. " (borrowed from " .. vim.fs.basename(entry.file) .. ")" end
      else
        note = "; " .. err .. ", falling back to host compiler"
      end
    end
  end

  if not cmd then
    local build = M.config.compilers[ft]
    if not build then return nil end
    cmd = build(src, out, { dir = dir, opt = M.config.opt_level, intel = M.config.intel and is_x86 })
  end

  if M.config.stack.enabled and (ft == "c" or ft == "cpp") then
    table.insert(cmd, 2, "-fstack-usage")
  end
  return cmd, cwd, note
end

-- Live updates -------------------------------------------------------------

-- Remember the selection as extmarks (so it follows edits) and recompile
-- whenever the source buffer is written while the asm window is open.
local function track(buf, l1, l2)
  if state.src_buf ~= buf then
    clear_source_hl()
    if state.src_buf and vim.api.nvim_buf_is_valid(state.src_buf) then
      vim.api.nvim_buf_clear_namespace(state.src_buf, range_ns, 0, -1)
    end
  end
  state.src_buf = buf

  vim.api.nvim_buf_clear_namespace(buf, range_ns, 0, -1)
  local last = vim.api.nvim_buf_get_lines(buf, l2 - 1, l2, false)[1] or ""
  state.range = {
    vim.api.nvim_buf_set_extmark(buf, range_ns, l1 - 1, 0, { right_gravity = false }),
    vim.api.nvim_buf_set_extmark(buf, range_ns, l2 - 1, #last, { right_gravity = true }),
  }

  vim.api.nvim_clear_autocmds({ group = live_group })
  vim.api.nvim_create_autocmd("CursorMoved", { group = live_group, buffer = buf, callback = sync_asm })
  vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, { group = live_group, buffer = buf, callback = clear_asm_hl })
  if not M.config.live then return end
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = live_group,
    buffer = buf,
    callback = function()
      if not (state.win and vim.api.nvim_win_is_valid(state.win)) then return end
      local a = vim.api.nvim_buf_get_extmark_by_id(buf, range_ns, state.range[1], {})
      local b = vim.api.nvim_buf_get_extmark_by_id(buf, range_ns, state.range[2], {})
      if not (a[1] and b[1]) then return end
      M.show(a[1] + 1, math.max(a[1], b[1]) + 1, buf)
    end,
  })
end

-- Entry point ----------------------------------------------------------------

local run_id = 0

function M.show(l1, l2, buf)
  -- Live updates pass `buf`; only a user-run :AsmView moves focus to a float.
  local focus = buf == nil and M.config.window.float
  buf = buf or vim.api.nvim_get_current_buf()
  local src_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(src_win) ~= buf then
    src_win = vim.fn.win_findbuf(buf)[1] or src_win
  end
  local ft = vim.bo[buf].filetype
  local src_lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  l2 = math.min(l2, #src_lines)
  l1 = math.min(l1, l2)

  local ext = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":e")
  if ext == "" then ext = ft end
  if ext:match("^h") then ext = ft == "cpp" and "cpp" or "c" end -- compile headers as source, not PCH

  local tmpdir = vim.fn.tempname()
  vim.fn.mkdir(tmpdir, "p")
  local src_name = "nvim_asm_src." .. ext
  local src, out = tmpdir .. "/" .. src_name, tmpdir .. "/out.s"
  vim.fn.writefile(src_lines, src)

  local cmd, cwd, note = resolve_command(buf, ft, src, out)
  if not cmd then
    vim.fn.delete(tmpdir, "rf")
    return vim.notify("asmview: no compiler configured for '" .. ft .. "'", vim.log.levels.WARN)
  end

  track(buf, l1, l2)
  run_id = run_id + 1
  local id = run_id

  local function finish(lines, marks, srcmap)
    if id ~= run_id then return end -- a newer run has started; drop this result
    marks = marks or {}
    if note then
      table.insert(lines, 1, note)
      for _, m in ipairs(marks) do m.row = m.row + 1 end
      if srcmap then table.insert(srcmap, 1, false) end
    end
    show_output(lines, marks, srcmap, src_win, focus)
  end

  local ok, err = pcall(vim.system, cmd, { text = true, cwd = cwd }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        vim.fn.delete(tmpdir, "rf")
        local lines = vim.split(res.stderr or "", "\n")
        table.insert(lines, 1, "; compile failed: " .. table.concat(cmd, " "))
        return finish(lines)
      end

      local body, labels, used, bodymap = filter(vim.fn.readfile(out), src_name, l1, l2, src_lines)
      local su = M.config.stack.enabled and read_su(tmpdir, cwd, src_name) or nil
      vim.fn.delete(tmpdir, "rf")

      if #body == 0 then
        return finish({
          ("; no code for lines %d-%d"):format(l1, l2),
          "; (optimized away, inlined elsewhere, or never called)",
        })
      end

      local header, marks = {}, {}
      if su then
        header = stack_header(su, used)
        for _, l in ipairs(labels) do
          local e = su_lookup(su, l.func)
          if e then
            table.insert(marks, { row = l.row + #header, text = "  " .. su_text(e), hl = su_hl(e) })
          end
        end
      end

      local srcmap = {}
      for _ = 1, #header do table.insert(srcmap, false) end
      vim.list_extend(srcmap, bodymap)
      local lines = vim.list_extend(header, body)

      local d = M.config.demangle[ft]
      if d and vim.fn.executable(d[1]) == 1 then
        vim.system(d, { stdin = table.concat(lines, "\n"), text = true }, function(r)
          vim.schedule(function()
            local demangled = vim.split(r.stdout or "", "\n", { trimempty = true })
            if r.code ~= 0 or #demangled ~= #lines then
              return finish(lines, marks, srcmap) -- keep row mappings intact
            end
            finish(demangled, marks, srcmap)
          end)
        end)
      else
        finish(lines, marks, srcmap)
      end
    end)
  end)

  if not ok then
    vim.fn.delete(tmpdir, "rf")
    finish({ "; could not run " .. cmd[1], "; " .. tostring(err) })
  end
end

return M
